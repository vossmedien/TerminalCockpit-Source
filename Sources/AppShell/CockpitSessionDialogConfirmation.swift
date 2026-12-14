import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import SessionFeature

/// What a `cockpit_session_answer` request did; `reason` names a refusal for the receipt.
struct DialogAnswerOutcome {
    let applied: Bool
    let line: String
    var reason: String? = "dialog_not_answered"
}

/// How long a pressed option may take until the CLI shows it took it; tests shorten it.
@MainActor
enum DialogAnswerConfirmation {
    static var timeout: Duration = .seconds(20)
    /// Tests take the typed reply of a text-listed option here; nil types it into the session.
    static var textDelivery: (@MainActor (CockpitQuestion, String) async -> Bool)?
    /// Tests take a lead's note (intent, text) here; nil enqueues it in the lead's input journal (TC#147).
    static var leadDelivery: (@MainActor (String, String) async -> Bool)?
    static let idRequiredCode = "DIALOG_ID_REQUIRED"
    /// Questions whose answer may have left unconfirmed (`answerLockKeys`): never answered again, on any way (TC#220).
    static var sentTexts = Set<String>()
    /// When each of those keys was set; a lock lapses after `retryAfter` (TC#343). A key without a time never does.
    static var lockedAt: [String: Date] = [:]
    /// The questions a request without dialog id found open when it was put off (TC#220), by request id.
    static var deferredQuestions: [String: Set<String>] = [:]
    /// A key the CLI did not confirm may still be read late; the same dialog is not pressed again before.
    static var retryAfter: TimeInterval = 60
    private static var unconfirmed: [SessionID: (key: String, at: Date)] = [:]

    static func note(_ session: SessionID, key: String?, now: Date = Date()) {
        unconfirmed[session] = key.map { ($0, now) }
    }

    static func awaits(_ session: SessionID, key: String, now: Date = Date()) -> Bool {
        guard let sent = unconfirmed[session], sent.key == key else { return false }
        return now.timeIntervalSince(sent.at) < retryAfter
    }
}

extension CockpitRootView {
    /// A key pressed into the terminal; the native reply paths confirm their own delivery.
    static func answersOnScreen(_ question: CockpitQuestion) -> Bool {
        if case .codexAsync = question.route {
            return false
        }
        return !question.choices.isEmpty
    }

    /// A Claude dialog its transcript holds open and the tile shows, though the question list has no single
    /// entry for it (TC#63, 4A93B1: the receipt listed "1 Jetzt signieren / 2 Nicht signieren" and still said
    /// "keine eindeutige offene Auswahlfrage"). Only one declared single-choice page whose labels the screen
    /// shows at their numbers counts; the answer is then confirmed by the transcript alone.
    func visibleClaudeDialog(_ session: WorkspaceSession) -> CockpitQuestion? {
        guard session.isClaudeSession, let attention = ClaudeActivityMonitor.shared.attention[session.id],
              attention.dialog != nil, let occurrence = attention.dialogOccurrenceID,
              let outline = attention.dialogOutline, outline.steps.count == 1, let step = outline.steps.first,
              !step.multiSelect, let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning
        else { return nil }
        let card = TerminalChoicePage.card(on: runtime.lifecycle.liveScreenText)
        guard Self.screenShows(step.options.map(\.label), card.choices) else { return nil }
        var question = CockpitQuestion(
            sessionID: session.id, project: session.project, question: card.prompt ?? step.question, route: .openOnly,
        )
        question.dialog = QuestionDialog(outline)
        question.occurrenceID = occurrence
        question.choices = card.choices
        question.freeTextChoice = card.freeText
        question.choicePrompt = card.prompt
        return question
    }

    /// Every declared label at its number, the screen's row cut off at most ("Jetzt sig…").
    nonisolated static func screenShows(_ labels: [String], _ choices: [TerminalChoice]) -> Bool {
        guard !labels.isEmpty, choices.count >= labels.count else { return false }
        return labels.enumerated().allSatisfy { index, label in
            let shown = choices[index]
            let row = shown.label.trimmingCharacters(in: CharacterSet(charactersIn: " …"))
            return shown.number == index + 1 && !row.isEmpty && (row == label || label.hasPrefix(row))
        }
    }

    /// Polls until the CLI took the answer or the confirmation time is up; a remote tile's transcript is
    /// pulled here meanwhile (`TranscriptPulls`, TC#256).
    func confirmDialogAnswer(_ question: CockpitQuestion, token: String?) async -> Bool {
        let wait = TranscriptPulls(question.sessionID)
        while ContinuousClock.now < wait.deadline {
            if dialogAnswerArrived(question, token: token) {
                return true
            }
            await wait.pullIfDue()
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
        }
        return dialogAnswerArrived(question, token: token)
    }

    /// A declared Claude dialog counts as answered once its call is no longer the pending one, which only its
    /// transcript's answer ends; a page of a longer dialog, or a screen choice, once the tile shows another.
    func dialogAnswerArrived(_ question: CockpitQuestion, token: String?) -> Bool {
        let pending = ClaudeActivityMonitor.shared.attention[question.sessionID]?.dialogOccurrenceID
        return Self.answerArrived(
            occurrence: question.route == .openOnly ? question.occurrenceID : nil, pendingCall: pending,
            pages: question.dialog?.steps.count ?? 1, before: token,
            now: token == nil ? nil : openDialogToken(question.sessionID),
        )
    }

    nonisolated static func answerArrived(
        occurrence: String?, pendingCall: String?, pages: Int, before: String?, now: String?,
    ) -> Bool {
        if let occurrence {
            if pendingCall != occurrence {
                return true
            }
            // The transcript ends a single page; its screen alone proves nothing (a mirror out of view).
            guard pages > 1 else { return false }
        }
        guard let before else { return false }
        return now != before
    }
}

/// A decision a session asked in its own words ("❓ Entscheidung … 1) … 4)") with no selection on screen: the
/// inbox offers its options (`answerOptions`), so `cockpit_session_answer` takes them too, numbered as listed, and
/// types the chosen one as the session's reply the way the inbox does (TC#147 follow-up). The dialog id a receipt
/// named binds the instance and the options shown; without it only the one dialog open, asked before the request,
/// takes it (TC#207), so a request never lands in a later question as typed words.
extension CockpitRootView {
    /// The session's one waiting question, if it is such a decision and the tile shows no selection.
    func openTextChoiceQuestion(_ sessionID: SessionID) -> CockpitQuestion? {
        let open = questionCenter.desk.filter {
            $0.sessionID == sessionID && !questionCenter.wasAnswered($0) && !questionCenter.isDelivering($0.id)
        }
        guard open.count == 1, let question = open.first, question.route == .terminal, question.choices.isEmpty,
              !question.answerOptions.isEmpty, openDialogSummary(sessionID) == nil else { return nil }
        return question
    }

    /// The question instance, its tile binding and the options as listed: options that change (a suggestion
    /// arriving) make another dialog.
    func textChoiceToken(_ question: CockpitQuestion) -> String? {
        dialogBinding(question.sessionID).map { binding in
            let base = CockpitSessionDialogIdentity.token(question, binding: binding)
            let parts = [base] + question.answerOptions
            let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1E}").utf8))
            return "dlg-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// The question as a receipt names it.
    func textChoiceSummary(_ sessionID: SessionID) -> SessionDialogSummary? {
        guard let question = openTextChoiceQuestion(sessionID) else { return nil }
        return .init(
            prompt: question.question,
            options: question.answerOptions.enumerated().map { "\($0.offset + 1) \($0.element)" },
            id: textChoiceToken(question),
        )
    }

    /// Types the option's words within one bounded attempt; words that may have left are never typed again.
    func answerTextChoice(
        _ question: CockpitQuestion, request: SessionDialogAnswerRequest, label: String,
    ) async -> DialogAnswerOutcome {
        let token = textChoiceToken(question)
        let summary = SessionGoalInputHold.describe(textChoiceSummary(question.sessionID))
        // Without an id only the one open dialog asked before the request, no user turn since (TC#207, TC#147).
        if let token, Self.needsExplicitDialogID(
            question,
            request: request,
            userTurnAt: userTurnAt(question.sessionID),
        ) {
            let code = DialogAnswerConfirmation.idRequiredCode
            let why = "Ohne Dialog-ID nur eine Frage, die vor der Anfrage offen war; nichts gewählt. Offen ist \(token)"
            return .init(applied: false, line: "\(code): \(label): \(why): \(summary)", reason: code)
        }
        guard let token, (request.dialog ?? token) == token else {
            return .init(applied: false, line: Self.closedDialog(
                label, named: request.dialog ?? "", open: token ?? "–", summary: summary,
            ))
        }
        let options = question.answerOptions
        guard options.indices.contains(request.option - 1) else {
            return .init(applied: false, line: missingOption(label, request.option, summary))
        }
        let unconfirmed = { (reason: String) in DialogAnswerOutcome(applied: false, line: String(
            localized: "\(label): Option \(request.option) gesendet, CLI nicht bestätigt: \(summary)", bundle: .main,
        ), reason: reason) }
        guard !answerLocked(question) else { return unconfirmed("dialog_answer_pending") }
        let (delivered, mayHaveSent) = await deliverTextChoice(
            question, text: options[request.option - 1], request: request,
        )
        if !delivered, mayHaveSent {
            lockAnswer(question)
        }
        guard delivered else {
            guard mayHaveSent else {
                return .init(applied: false, line: "\(label): Option \(request.option) nicht zugestellt: \(summary)")
            }
            return unconfirmed("dialog_answer_unconfirmed")
        }
        return .init(applied: true, line: String(
            localized: "\(label): Option \(request.option) gewählt.", bundle: .main,
        ), reason: nil)
    }

    /// The inbox's way (`deliverInboxAnswer`): the user's reply path within one short attempt, so a busy
    /// session holds neither the control loop nor a retry that may type twice.
    private func deliverTextChoice(
        _ question: CockpitQuestion, text: String, request: SessionDialogAnswerRequest,
    ) async -> (Bool, Bool) {
        // A lead's prose question takes no keys: the option goes through its journal, never typed into its
        // tile (TC#147 review); nothing typed may have left.
        if leadBindingTakingNote(question) != nil {
            guard CockpitQuestionInFlight.ids.insert(question.id).inserted else { return (false, false) }
            defer { CockpitQuestionInFlight.ids.remove(question.id) }
            let journaled = await journalLeadChoice(question, text: text, request: request)
            if journaled {
                settleAnswered(question)
            }
            return (journaled, false)
        }
        if let deliver = DialogAnswerConfirmation.textDelivery {
            return await (deliver(question, text), true)
        }
        let probe = CockpitInboxAnswerQueue.TypingProbe()
        let attempt = CockpitInboxAnswerQueue.attemptLength
        let delivered = await CockpitInboxAnswerQueue.$attemptDeadline.withValue(attempt) {
            await CockpitInboxAnswerQueue.$typingProbe.withValue(probe) {
                await CockpitUserChannel.answeringAsAgent(question.sessionID) {
                    await deliverQuestionConfirmed(question, text: text, recordAsUser: true)
                }
            }
        }
        return (delivered, probe.mayHaveSent)
    }

    /// The Inbox's note for a lead's open question (`queueInboxAnswerNote`): a Cockpit message naming the
    /// caller, never the user's words; one intent per request, so the request taken again is the same note.
    private func journalLeadChoice(
        _ question: CockpitQuestion, text: String, request: SessionDialogAnswerRequest,
    ) async -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == question.sessionID }) else { return false }
        let caller = switch request.origin {
        case let .managed(sessionID): "session:" + sessionID.lowercased()
        case let .external(agentID, _): "external:" + agentID
        case .app: "app"
        case .legacy: "legacy"
        }
        let intent = "session-answer:" + request.id
        let note = SessionInputSender.cockpit.typed(Self.inboxAnswerNoteText(
            questionID: inboxQuestionOccurrence(question).map(CockpitInboxProjection.questionEventID) ?? question.id,
            question: question.question, answer: text, caller: caller, open: true,
        ), claude: session.isClaudeSession)
        if let deliver = DialogAnswerConfirmation.leadDelivery {
            return await deliver(intent, note)
        }
        let receipt = await enqueueNativeInstruction(
            intentID: intent, payloadIdentity: request.id, text: note, into: session, sender: .cockpit,
        )
        return NativeInstructionJournal.shared.records[intent] != nil && ![.rejected, .failed].contains(receipt.phase)
    }
}

/// A dialog of several open questions (52ee4ddf) takes one option per open question, in order, as the card's whole
/// answer (`wholeDialogAnswers`); a list leaving one open chooses nothing (TC#207), nor do approvals and prose. Without
/// the dialog id only a dialog asked before the request takes it; a walk that may have pressed steps never repeats.
extension CockpitRootView {
    static let optionListRefusal = "Eine Optionsliste beantwortet nur einen Dialog mit mehreren offenen Fragen, "
        + "je offene Frage genau eine ihrer Optionen; nichts gewählt."

    func answerWholeDialog(
        _ question: CockpitQuestion, request: SessionDialogAnswerRequest, token: String?, label: String,
        summary: String,
    ) async -> DialogAnswerOutcome {
        let text = (request.options ?? [request.option]).map(String.init).joined(separator: "\n")
        let list = text.replacingOccurrences(of: "\n", with: ", ")
        guard question.asksSeveralOpenSteps, wholeDialogAnswers(question, text: text) != nil else {
            return .init(applied: false, line: "\(label): \(Self.optionListRefusal) \(summary)")
        }
        if Self.needsExplicitDialogID(question, request: request, userTurnAt: userTurnAt(question.sessionID)) {
            return DialogAnswerConfirmation.wholeDialogIDRequired(label: label, summary: summary)
        }
        let line = "\(label): Optionen \(list) evtl. teilweise gewählt, nicht bestätigt: \(summary)"
        guard !answerLocked(question) else {
            return .init(applied: false, line: line, reason: "dialog_answer_pending")
        }
        let (delivered, mayHaveSent) = await deliverWholeDialog(question, text: text, token: token)
        guard delivered else {
            guard mayHaveSent else {
                return .init(applied: false, line: "\(label): Optionen \(list) nicht zugestellt: \(summary)")
            }
            lockAnswer(question)
            return .init(applied: false, line: line, reason: "dialog_answer_unconfirmed")
        }
        return .init(applied: true, line: "\(label): Optionen \(list) gewählt.", reason: nil)
    }
}
