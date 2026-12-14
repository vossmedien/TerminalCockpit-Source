import AutomationDomain
import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import InboxFeature

/// The tile side of `CockpitInboxAnswerQueue` (TC#133): one attempt for an inbox answer, the
/// Cockpit message for a closed question, and the inbox event that shows what became of it.
extension CockpitRootView {
    /// One open question of the session asking again the same "❓ Entscheidung:" paragraph (TC#138);
    /// an answered entry or later user turn asks nothing again, and any other later question never takes it (TC#133).
    static func reasked(_ event: InboxEvent, among open: [CockpitQuestion], userTurnAt: Date?) -> CockpitQuestion? {
        guard event.status != .resolved, userTurnAt.map({ $0 <= event.createdAt }) ?? true,
              let decision = askedDecision(event.body) else { return nil }
        let matches = open.filter { askedDecision($0.fullText ?? $0.question) == decision }
        return matches.count == 1 ? matches.first : nil
    }

    /// The paragraph of the decision, its options included; a marker line without words of its own (its
    /// text is the next line's) is no decision to compare.
    private static func askedDecision(_ text: String) -> String? {
        guard let found = ReplyMarker.find(in: text), found.marker == .decision, !found.isInferred else { return nil }
        let paragraph = text.components(separatedBy: "\n\n").first { paragraph in
            paragraph.split(separator: "\n").contains { line in
                guard line.contains("❓"), let colon = line.firstIndex(of: ":") else { return false }
                return !line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).isEmpty
            }
        }
        return paragraph?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What a failed attempt means for the answer: try again, send it as a note, or give up.
    enum InboxAnswerFailure: Equatable { case wait(String), stuck(String), closed, final(String) }

    static func classifyInboxAnswerFailure(_ failure: CockpitQuestionDelivery.Failure?) -> InboxAnswerFailure {
        guard let failure else {
            return .final(String(localized: "Die Antwort wurde nicht bestätigt zugestellt.", bundle: .main))
        }
        switch failure.kind {
        case .unsent: return .wait(failure.text)
        case .handled: return failure.text == CockpitQuestionDelivery.inFlightText ? .wait(failure.text) : .closed
        case .gone: return .closed
        case .failed: break
        }
        switch failure.text {
        case freeTextMissingText: return .stuck(dialogUnreadableText)
        case CockpitAnswerRace.coordinatorTextWaitingText: return .stuck(failure.text)
        case answerFailure(ClaudeDialogOpenError(), draft: nil),
             answerFailure(SessionCommandUIError.runtimeUnavailable, draft: nil): return .wait(failure.text)
        case CockpitQuestionDelivery.questionChangedText: return .closed
        default: return .final(failure.text)
        }
    }

    var inboxAnswerHooks: CockpitInboxAnswerQueue.Hooks {
        CockpitBoardUnverifiable.shared.prepareInboxPass(mirrored: automation?.inboxProjection.mirroredItems ?? [])
        return .init(
            sessionKey: { [self] request in
                if let session = CockpitInboxTileDialog.answerSessionKey(request.eventID) {
                    return session
                }
                guard let automation, let item = try? await automation.inbox.item(id: request.eventID) else {
                    return nil
                }
                return (inboxAnswerSession(item.event)?.id ?? item.event.source.sessionID)?.rawValue.uuidString
            },
            attempt: { [self] request in await attemptInboxAnswer(request) },
            noteState: { intent in await Self.inboxAnswerNoteState(intent) },
            announce: { [self] request, announcement in await announceInboxAnswer(request, announcement) },
            expireNote: { intent, reason in await Self.expireInboxAnswerNote(intent, reason: reason) },
        )
    }

    func attemptInboxAnswer(_ request: InboxActionRequest) async -> InboxAnswerAttempt {
        guard let automation else { return .notReady("Cockpit-Mitteilungen nicht verfügbar.") }
        if request.eventID.hasPrefix(CockpitInboxTileDialog.eventPrefix) {
            let local = CockpitInboxBatchReceipts.shared.isLocal(request.id)
            let question = local ? localTileBatchQuestion(for: request) : tileDialogQuestion(for: request)
            guard let question else { return .failed(CockpitInboxTileDialog.confirmInTile) }
            return await attemptTileAnswer(request, to: question)
        }
        guard let item = try? await automation.inbox.item(id: request.eventID) else {
            return .failed("Mitteilung nicht gefunden.")
        }
        return await attemptInboxAnswer(request, item: item)
    }

    /// One attempt against the entry: unverifiable board decisions route to the current lead (TC#289);
    /// otherwise open questions take the answer, closed ones go as notes (TC#133, TC#138, TC#141, TC#76).
    func attemptInboxAnswer(_ request: InboxActionRequest, item: InboxItem) async -> InboxAnswerAttempt {
        if let attempt = await attemptUnverifiableInboxAnswer(request, item: item) {
            return attempt
        }
        if !CockpitInboxBatchReceipts.shared.isLocal(request.id),
           let refusal = inboxCallerRefusal(request, item: item) {
            return refusal
        }
        guard let sessionID = item.event.source.sessionID,
              let session = windowRegistry.hotSession(for: sessionID) else {
            return .failed(String(localized: "Die Session der Rückfrage ist nicht mehr offen.", bundle: .main))
        }
        let open = questionCenter.desk.filter { $0.sessionID == sessionID }
        let question = open.first { inboxQuestionOccurrence($0).map(CockpitInboxProjection.questionEventID) == item.id }
            ?? Self.reasked(item.event, among: open, userTurnAt: questionCenter.userTurn(sessionID))
        // Within `recognitionGrace` of a start the inbox may still hold the question open before the
        // question center read its tile again; a note then would miss the dialog still shown.
        let listedAfterStart = item.event.status == .waiting
            && Date().timeIntervalSince(CockpitInboxAnswerQueue.shared.startedAt)
            < CockpitInboxAnswerQueue.recognitionGrace
        // The note follows the admission of every `cockpit_note`: an input request of the session that would
        // take it as its answer holds it, a question only asked at a turn's end does not (TC#141 review).
        let notesHeld = question == nil && !listedAfterStart
            && questionCenter.blocksNoteInput(to: sessionID, ownChannel: reachesOverOwnChannel(session))
        switch InboxAnswerRoute.route(
            questionOpen: question != nil, listedAfterStart: listedAfterStart, notesHeld: notesHeld,
        ) {
        case .answer:
            guard let question else { return .notReady(Self.notRecognizedYetText) }
            // A lead's prose question takes a confirmed note through its journal, never typing (TC#147).
            if leadBindingTakingNote(question) != nil {
                return await queueLeadAnswerNote(request, item: item, session: session, question: question)
            }
            return await deliverInboxAnswer(request.text ?? "", to: question)
        case .awaitRecognition: return .notReady(Self.notRecognizedYetText)
        case .holdNote: return .notReady(InboxAnswerRoute.noteHeldText)
        case .note: return await queueInboxAnswerNote(request, item: item, session: session)
        }
    }

    /// Types one short attempt into its open question; a waiting hook keeps partial picks until complete (TC#288).
    /// An AskUserQuestion whose hook no longer waits (it ends after about an hour, TC#267) takes keys only as the
    /// marked fallback of ADR 0027: every reason then says so (TC#405).
    func deliverInboxAnswer(_ given: String, to question: CockpitQuestion) async -> InboxAnswerAttempt {
        let hookWaits = ClaudePermissionApprovals.shared.waitingRequest(for: question) != nil
        // Only Claude's AskUserQuestion has a question hook; a Codex or permission dialog never had one.
        let keyFallback = !hookWaits && question.dialog != nil && question.route == .openOnly
            && !isAPIQuestion(question)
            && workspaceSessions.first(where: { $0.id == question.sessionID })?.isClaudeSession == true
        let attempt = await deliverInboxAnswer(given, to: question, hookWaits: hookWaits)
        return keyFallback ? Self.markedKeyFallback(attempt) : attempt
    }

    private func deliverInboxAnswer(
        _ given: String, to question: CockpitQuestion, hookWaits: Bool,
    ) async -> InboxAnswerAttempt {
        if !hookWaits || answerLocked(question), let refusal = inboxAnswerRefusal(given, to: question) {
            return .failed(refusal)
        }
        let text = question.inboxDialogReply(given) ?? given
        let actionID = UUID(), probe = CockpitInboxAnswerQueue.TypingProbe(), lock = answerLockKeys(question)
        let (delivered, kept) = await CockpitInboxAnswerQueue.attempting(probe: probe) {
            if let route = CockpitInboxHygieneClock.answerOverride {
                return await route(question, text)
            }
            return await CockpitUserChannel.answeringAsAgent(question.sessionID) {
                await deliverQuestionConfirmed(question, text: text, recordAsUser: true, actionID: actionID)
            }
        }
        guard !delivered else { return kept.map(InboxAnswerAttempt.kept) ?? .delivered }
        // Words that may have left lock every answer way under the keys taken before typing (TC#222).
        if probe.mayHaveSent {
            lockAnswer(keys: lock)
        }
        return Self.inboxAnswerOutcome(CockpitQuestionDelivery.take(actionID), mayHaveSent: probe.mayHaveSent)
    }

    /// A failed attempt that may have pasted or sent its words is never tried again, neither as answer
    /// nor as note: its Return may have answered the question that is gone now (TC#133 review).
    static func inboxAnswerOutcome(
        _ failure: CockpitQuestionDelivery.Failure?, mayHaveSent: Bool,
    ) -> InboxAnswerAttempt {
        guard !mayHaveSent else {
            return .failed([mayHaveSentText, failure?.text].compactMap(\.self).joined(separator: " "))
        }
        return switch classifyInboxAnswerFailure(failure) {
        case let .wait(reason): .notReady(reason)
        case let .stuck(reason): .stuck(reason)
        case .closed: .questionClosed
        case let .final(reason): .failed(reason)
        }
    }

    /// The answer as a Cockpit message through the session's durable input journal (a Claude tile's own
    /// socket beside an open dialog, OpenCode's API, else typed only into a free input): it waits there while
    /// the session works and survives a restart; the same request ID is one intent. It quotes the question
    /// and names its request ID, which ties note, entry and receipt to it. `open`: a lead's question still
    /// open takes it as its answer (TC#147), otherwise the question was closed on arrival.
    func queueInboxAnswerNote(
        _ request: InboxActionRequest, item: InboxItem, session: WorkspaceSession, open: Bool = false,
    ) async -> InboxAnswerAttempt {
        let intent = Self.inboxAnswerIntent(request.id)
        let note = Self.inboxAnswerNoteText(
            questionID: item.id, question: item.event.body, answer: request.text ?? "", caller: request.caller,
            open: open,
        )
        let text = SessionInputSender.cockpit.typed(note, claude: session.isClaudeSession)
        let receipt = await enqueueNativeInstruction(
            intentID: intent, payloadIdentity: request.id, text: text, into: session, sender: .cockpit,
        )
        // Not in the journal: nothing began (target not connected, stopped, the intent not recorded); later.
        guard NativeInstructionJournal.shared.records[intent] != nil else {
            return .notReady(receipt.detail ?? "Die Mitteilung konnte noch nicht eingereiht werden.")
        }
        return [.rejected, .failed].contains(receipt.phase)
            ? .failed(receipt.detail ?? "Die Mitteilung wurde nicht angenommen.") : .noteQueued(intentID: intent)
    }

    static func inboxAnswerIntent(_ requestID: String) -> String {
        "inbox-answer:" + requestID
    }

    /// The note an Inbox caller's answer becomes for a lead's still open question, or one closed meanwhile.
    nonisolated static func inboxAnswerNoteText(
        questionID: String, question: String, answer: String, caller: String, open: Bool = false,
    ) -> String {
        let asked = question.count > 300 ? String(question.prefix(300)) + "…" : question
        let sender = caller.hasPrefix("external:") ? String(caller.dropFirst("external:".count)) : caller
        let state = open ? "" : "; die Rückfrage war beim Eintreffen nicht mehr offen"
        return "Antwort auf deine \(open ? "" : "vorige ")Rückfrage („\(asked)“, Frage-ID \(questionID)), "
            + "über die Inbox von \(sender)" + state + ":\n\n" + answer
    }

    func announceInboxAnswer(
        _ request: InboxActionRequest, _ announcement: CockpitInboxAnswerQueue.Announcement,
    ) async {
        await handleUnverifiableInboxAnswerAnnouncement(request, announcement)
        let item = try? await automation?.inbox.item(id: request.eventID)
        let session = item.flatMap { inboxAnswerSession($0.event) }
        let label = session.map { "\($0.project) · \($0.session)" } ?? item?.event.source.label ?? request.eventID
        let event = Self.inboxAnswerEvent(request, announcement, label: label, source: item?.event.source)
        let id = event.id
        // Only a change; and a settled answer never reads as waiting again (a late `waiting` after `track`).
        guard CockpitFinishedWork.completions.last(where: { $0.id == id }).map({
            ($0.status != event.status || $0.body != event.body) && ($0.status == .working || event.status != .working)
        }) ?? true else { return }
        CockpitFinishedWork.completions.removeAll { $0.id == id }
        CockpitFinishedWork.completions.append(event)
        guard case let .failed(reason) = announcement, let session else { return }
        await orchestration?.noteSessionEvent(
            event.title + ": " + reason, sessionID: session.id, sessionTitle: label, failed: true, event: true,
        )
    }

    static func inboxAnswerEvent(
        _ request: InboxActionRequest, _ announcement: CockpitInboxAnswerQueue.Announcement, label: String,
        source: InboxSource?,
    ) -> InboxEvent {
        let (kind, status, title, reason): (InboxEvent.Kind, InboxEvent.Status, String, String?) = switch announcement {
        case let .waiting(reason):
            (.result, .working, String(localized: "Antwort wartet auf Zustellung", bundle: .main), reason)
        case let .delivered(detail):
            (.result, .resolved, String(localized: "Antwort zugestellt", bundle: .main), detail)
        case let .kept(detail):
            (.result, .resolved, String(localized: "Antwort gemerkt", bundle: .main), detail)
        case let .failed(reason):
            (.failure, .failed, String(localized: "Antwort nicht zugestellt", bundle: .main), reason)
        case let .unconfirmed(reason):
            (.failure, .unknown, String(localized: "Antwort-Zustellung unbestätigt", bundle: .main), reason)
        }
        let answer = request.text ?? ""
        let preview = answer.count > 200 ? String(answer.prefix(200)) + "…" : answer
        var origin = source ?? InboxSource(label: label)
        (origin.questionID, origin.dialogKey) = (nil, nil)
        return InboxEvent(
            id: "inbox-answer|" + request.id, kind: kind, status: status, title: title + " · " + label,
            body: [reason, "„" + preview + "“"].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n\n"),
            source: origin, createdAt: request.createdAt, updatedAt: Date(),
        )
    }

    static let dialogUnreadableText = String(
        localized: """
        Der Dialog in der Kachel zeigt gerade keine lesbare Freitextzeile (etwa außerhalb des Sichtbereichs); \
        die Antwort wartet, bis er sie zeigt.
        """,
        bundle: .main,
    )
    static let notRecognizedYetText = String(
        localized: "Die Rückfrage ist nach dem Start noch nicht wieder erkannt; die Antwort wartet auf sie.",
        bundle: .main,
    )
    static let mayHaveSentText = String(
        localized: """
        Die Antwort wurde in die Kachel eingegeben, ihre Zustellung aber nicht bestätigt; sie wird nicht \
        erneut gesendet, damit sie nicht doppelt ankommt. Bitte in der Session nachsehen.
        """,
        bundle: .main,
    )
}
