import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import InboxFeature
import ProjectFeature
import ReleaseChannelFeature

@MainActor
enum CockpitInboxHygieneClock {
    /// The first pass after launch is the one-time clean-up of the history; then once a minute.
    static let interval: TimeInterval = 60
    static var lastRun: Date?
    static var lastPublished: [InboxDecisionEntry]?
    /// Hook for a dedicated terminal-dialog answer route (briefing #20). Nil uses the Mac's own
    /// answer path (`deliverQuestionConfirmed`), the same one the popup and the iPhone use.
    static var answerOverride: (@MainActor (CockpitQuestion, String) async -> Bool)?
    /// When each tile dialog was first listed (`CockpitInboxTileDialog`), for a stable entry date.
    static var tileDialogSeen: [String: Date] = [:]
    /// Tile questions a caller archived (`CockpitInboxTileDialog.archive`), while they wait.
    static var tileDialogArchived: Set<String> = []
}

extension CockpitRootView {
    /// The open decisions for `cockpit_inbox_decisions`; written only when they changed.
    func publishInboxDecisions(now: Date = Date()) async {
        guard let automation, let page = try? await automation.inboxProjection.persistence.inboxPage(
            .init(filter: .decisions, limit: 200, now: now),
        ) else { return }
        let facts = Self.inboxDeskFacts(questionCenter) {
            inboxQuestionOccurrence($0).map(CockpitInboxProjection.questionEventID)
        }
        let heldByYolo = Set(questionCenter.desk.filter { yoloHoldsAttention($0, now: now) }
            .compactMap { inboxQuestionOccurrence($0).map(CockpitInboxProjection.questionEventID) })
        let snoozeDeadlines = inboxSnoozeDeadlines(now: now)
        let latch = CockpitScopeStopLatch.shared
        let requiresAnswerableQuestions = didBootstrapWorkspace && questionCenter.closures.didRestore
        let listed = Self.activePublishedDecisions(
            Self.listedDecisions(page.items, facts: facts, heldByYolo: heldByYolo),
            stoppedProjects: latch.loadFailed ? [] : latch.state.projects,
            stoppedSessions: latch.loadFailed ? [] : latch.state.sessions,
            requireAnswerableQuestions: requiresAnswerableQuestions,
        )
        let decisions = inboxWithTileDialogs(
            listed, listedIDs: Set(page.items.map(\.id)), now: now, snoozeDeadlines: snoozeDeadlines,
        )
        let board = CockpitBoardWaitingQuestions.decisionEntries(
            CockpitBoardOverviewSource.shared.entries, excludingStopped: stoppedBoardTargets(),
        ) { CockpitCompanion.shared.askedAt($0, now: now) }
        let eligibility = unpublishedEligibility(
            facts, heldByYolo: heldByYolo, latch: latch, requiresAnswerableQuestions: requiresAnswerableQuestions,
            snoozeDeadlines: snoozeDeadlines,
        )
        let entries = await numberedInboxEntries(
            InboxOpenSet.entries(decisions: decisions, board: board), now: now, unpublishedEligibility: eligibility,
        )
        guard entries != CockpitInboxHygieneClock.lastPublished else { return }
        let desk = InboxDecisionDesk(inbox: .standard), snapshot = InboxDecisionSnapshot(
            writtenAt: now,
            entries: entries,
        )
        if await Task.detached(priority: .utility, operation: { (try? desk.publish(snapshot)) != nil }).value {
            CockpitInboxHygieneClock.lastPublished = entries
        }
    }

    /// The dialogs that wait in a tile without an inbox entry: hook permission and access requests, and
    /// shown questions the Inbox holds no entry for (`CockpitInboxTileDialog.question`): listed, or known
    /// to its projection in any state. One it never wrote (a failed write) still waits in the tile.
    func inboxTileDialogs(listedIDs: Set<String>) -> [CockpitInboxTileDialog] {
        let sessions = Dictionary(workspaceSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = ClaudePermissionApprovals.shared.open(questionCenter)
        let permissions = pending.compactMap { id, request -> CockpitInboxTileDialog? in
            guard let session = sessions[id] else { return nil }
            // A question's key starts with its session, as its answer's turn takes it (`answerSessionKey`).
            return .init(
                key: request.isQuestion ? id.rawValue.uuidString + "|" + request.requestID : request.requestID,
                kind: request.isQuestion ? .question : .permission, sessionID: id, projectID: session.projectID,
                title: "\(session.session): \(request.summary)",
            )
        }
        // The shown questions and those put off on the Mac (listed with `snoozed_until`): one the user
        // archived, snoozed or ignored in the inbox, or one whose answer is on its way, does not wait unseen.
        let questions = questionCenter.shownOrSnoozed.compactMap { question -> CockpitInboxTileDialog? in
            guard let session = sessions[question.sessionID], !questionCenter.isDelivering(question.id),
                  !questionCenter.wasAnswered(question) else { return nil }
            let entry = inboxQuestionOccurrence(question).flatMap { occurrence in
                let id = CockpitInboxProjection.questionEventID(occurrence)
                let known = listedIDs.contains(id) || automation?.inboxProjection.item(for: occurrence) != nil
                return known ? id : nil
            }
            let dialog = CockpitInboxTileDialog.question(
                question, session: session.session, projectID: session.projectID, inboxEventID: entry,
            )
            // A paused goal's choices stay its own: the inbox answer way takes them (`tileDialogQuestion`).
            return question.route == .goalWait ? dialog : dialog.map { withPlanApproval($0, session: session) }
        }
        return (permissions.map { withPlanApproval($0, session: sessions[$0.sessionID]) } + questions)
            .sorted { $0.eventID < $1.eventID }
    }

    static func decisionEntry(
        _ item: InboxItem, answerable: Bool, options: [String] = [], body: String? = nil, owed: Bool = false,
    ) -> InboxDecisionEntry {
        let event = item.event
        return InboxDecisionEntry(
            eventID: event.id, kind: event.kind.rawValue, status: event.status.rawValue, title: event.title,
            body: body ?? event.body, sessionID: event.source.sessionID?.rawValue.uuidString.lowercased(),
            projectID: event.source.projectID?.rawValue.uuidString.lowercased(), eventRevision: event.revision,
            groupedCount: item.disposition.groupedCount, updatedAt: event.updatedAt, answerable: answerable,
            options: answerable && !options.isEmpty ? options : nil, owed: owed ? true : nil,
        )
    }

    /// Answers run beside the pass in `CockpitInboxAnswerQueue` and wait durably for their session
    /// (TC#133); archive and lead decisions are quick and stay here.
    func runInboxActions(desk: InboxDecisionDesk = InboxDecisionDesk(inbox: .standard)) async {
        let queued = await Task.detached(priority: .utility) { desk.queued() }.value
        let hooks = inboxAnswerHooks
        await CockpitInboxAnswerQueue.shared.start(queued, desk: desk, hooks: hooks)
        await CockpitInboxAnswerQueue.shared.track(desk: desk, hooks: hooks)
        for receipt in queued where receipt.request.action != .answer {
            // The claim is durable before the effect: an exit or a failed `finish` leaves `unknown`, never a replay.
            guard await Task.detached(priority: .utility, operation: { (try? desk.claim(receipt)) == true }).value
            else { continue }
            let failure = await executeInboxAction(receipt.request)
            let phase: InboxActionReceipt.Phase = failure == nil ? .done : .failed
            // TC#421: a recorded decision that did not reach its worker says so on its `done` receipt.
            let detail = failure ?? CockpitLeadOwnCorrection.takeNote(receipt.request.leadDecision)
            await Task.detached(priority: .utility) { try? desk.finish(receipt, phase: phase, detail: detail) }.value
        }
    }

    /// Nil when carried out, otherwise why not. The caller is re-checked against the current setting.
    func executeInboxAction(_ request: InboxActionRequest) async -> String? {
        if let decision = request.leadDecision, request.action == .leadDecision {
            return await executeLeadDecision(decision, caller: request.caller)
        }
        guard let automation else { return "Cockpit-Mitteilungen nicht verfügbar." }
        guard !request.eventID.hasPrefix(CockpitInboxTileDialog.eventPrefix) else {
            // Right after a start the caller saw the list the last run wrote; it is on disk.
            let listed = CockpitInboxHygieneClock.lastPublished
                ?? InboxDecisionDesk(inbox: .standard).snapshot()?.entries
            let external = ExternalAgentControlSetting.isOn
            return CockpitInboxTileDialog.archive(
                request, listed: listed, externalAllowed: external,
                archived: &CockpitInboxHygieneClock.tileDialogArchived,
            )
        }
        guard let item = try? await automation.inbox.item(id: request.eventID) else {
            return "Mitteilung nicht gefunden."
        }
        guard Self.inboxCallerMayAct(request.caller, on: item.event, externalAllowed: ExternalAgentControlSetting.isOn)
        else { return "Keine Berechtigung für diese Mitteilung." }
        guard Self.inboxRevisionHolds(request, on: item.event) else {
            return "Die Mitteilung wurde inzwischen geändert (Revision \(item.event.revision))."
        }
        switch request.action {
        case .archive:
            var next = item.disposition
            next.visibility = .archived
            next.snoozedUntil = nil
            next.updatedAt = Date()
            next.revision += 1
            do {
                try await automation.inbox.applyDisposition(
                    next, expectedRevision: item.disposition.revision, expectedEventRevision: item.event.revision,
                )
                return nil
            } catch { return "Archivieren fehlgeschlagen: \(error.localizedDescription)" }
        case .answer:
            // Answers go through `CockpitInboxAnswerQueue`, never through this one-shot path.
            return "Antwort ohne Zustellweg."
        case .leadDecision:
            return "Lead-Entscheidung ohne Inhalt."
        }
    }

    static func undeliveredAnswerDetail(reason: String?) -> String {
        let base = String(localized: "Die Antwort wurde nicht bestätigt zugestellt.", bundle: .main)
        guard let reason, !reason.isEmpty else { return base }
        return base + " " + reason
    }

    /// A changed entry may have changed its meaning; a resolved or superseded one cannot anymore (a new
    /// failure still needs the revision the caller saw). Answers are not checked here: they hold for the
    /// same question (event ID) at any revision (`attemptInboxAnswer`, TC#133). Archiving a superseded
    /// question failed on its closing revision (AF25DF, 25.10.2026) and left it on the observer's list.
    static func inboxRevisionHolds(_ request: InboxActionRequest, on event: InboxEvent) -> Bool {
        event.revision == request
            .eventRevision || (request.action == .archive && [.resolved, .superseded].contains(event.status))
    }

    static func inboxCallerMayAct(_ caller: String, on event: InboxEvent, externalAllowed: Bool) -> Bool {
        if caller.hasPrefix("external:") {
            return externalAllowed
        }
        guard caller.hasPrefix("session:"), let session = event.source.sessionID else { return false }
        return caller.dropFirst("session:".count) == session.rawValue.uuidString.lowercased()
    }
}

extension CockpitQuestion {
    /// The replies a typed answer (`cockpit_inbox_action`) takes as one of this question's choices, in
    /// display order: a terminal selection by its label (`TerminalChoicePage.matchingChoice`), a native,
    /// text-listed, suggested or standard choice by its answer, a bare key with its option ("1) Behalten",
    /// 22.11.2026). Empty where only free text answers: a multi-select page (a tick leaves it open), an API
    /// console page (answered by number, which says nothing as a button) and labels a number would be
    /// mistaken for. A declared dialog offers only its own options: the text row it shows typed into is
    /// none (a cut answer stood as a fourth option, 1C31F1B7).
    var answerOptions: [String] {
        // Several questions in one: a single click would stand as the answer to all of them.
        guard route == .openOnly else {
            return asksSeveralInProse ? [] : textChoices.map(\.labeledAnswer)
        }
        // Unless their hook waits: each question's options, one pick per question, one answer (TC#267).
        let named = questionOptions.map(\.text)
        guard named.isEmpty else { return named }
        guard !asksSeveralOpenSteps, !dialogPageUnknown else { return [] }
        let declared = declaredOptionLabels
        let offered = choices.filter { choice in
            !choice.isMetaOption && choice != freeTextChoice
                && declared.map { Self.isDeclared(choice.plainLabel, in: $0) } ?? true
        }
        guard !offered.contains(where: {
            $0.number == TerminalChoice.advance.number || $0.isCheckbox || Int($0.plainLabel) != nil
        }) else { return [] }
        // The screen cuts long labels; the answer way maps the whole one back (`inboxDialogReply`). Rows no
        // declared label stands for alone (two cut alike) offer no click that could mean the right one.
        guard declared != nil else { return offered.map(\.plainLabel) }
        let labels = offered.compactMap { declaredLabel(of: $0) }
        return labels.count == offered.count && Set(labels).count == labels.count ? labels : []
    }

    /// Whether the question began, or the user wrote to its session, after an answer was requested.
    func askedAgain(after requested: Date, _ userTurn: Date?) -> Bool {
        [askedAt, userTurn].contains { $0.map { $0 > requested } ?? false }
    }

    /// The options the dialog declared for the page on screen; nil without a declared page.
    private var declaredOptionLabels: Set<String>? {
        guard let dialog, case let .step(index)? = dialogPage else { return nil }
        return Set(dialog.steps[index].options.map { QuestionDialog.comparable($0.label) })
    }

    /// The screen cuts long labels: one it shows cut still is its declared option.
    private static func isDeclared(_ label: String, in declared: Set<String>) -> Bool {
        let shown = QuestionDialog.comparable(label)
        return declared.contains(shown) || shown.count >= 8 && declared.contains { $0.hasPrefix(shown) }
    }
}

extension CockpitRootView {
    /// A tile question's answer; a lead's prose question takes its journal here too, never typing (TC#147).
    func attemptTileAnswer(_ request: InboxActionRequest, to question: CockpitQuestion) async -> InboxAnswerAttempt {
        guard leadBindingTakingNote(question) != nil else {
            return await deliverInboxAnswer(request.text ?? "", to: question)
        }
        guard let session = workspaceSessions.first(where: { $0.id == question.sessionID }) else {
            return .failed("Die Session der Rückfrage ist nicht mehr offen.")
        }
        let item = CockpitInboxTileDialog.noteItem(request, question: question)
        return await queueLeadAnswerNote(request, item: item, session: session, question: question)
    }

    /// Why this answer must not go out at all: several open steps take one whole answer, nothing in part,
    /// and a declared label has to stand for exactly one option on screen.
    func inboxAnswerRefusal(_ text: String, to question: CockpitQuestion) -> String? {
        if answerLocked(question) {
            return "Eine Antwort wurde schon eingegeben, ihre Zustellung nicht bestätigt; nichts erneut gesendet."
        }
        if question.dialogPageUnknown {
            return "Der Dialog zeigt keine erkennbare Seite, offene Fragen unbekannt; nichts zugestellt."
        }
        if question.asksSeveralOpenSteps, wholeDialogAnswers(question, text: text) == nil,
           question.questionOptions.isEmpty || question.hookPick(text) == nil {
            return "Unvollständige Antwort: Der Dialog braucht eine Zeile je offene Frage; nichts zugestellt."
        }
        return question.inboxDialogReply(text) == nil
            ? "Die Option ist in der Kachel nicht eindeutig zu finden; nichts gewählt." : nil
    }
}

extension CockpitRootView {
    private func inboxWithTileDialogs(
        _ listed: [InboxDecisionEntry], listedIDs: Set<String>, now: Date, snoozeDeadlines: [String: Date],
    ) -> [InboxDecisionEntry] {
        let dialogs = inboxTileDialogs(listedIDs: listedIDs)
        var seen = CockpitInboxHygieneClock.tileDialogSeen.filter { key, _ in dialogs.contains { $0.eventID == key } }
        dialogs.forEach { seen[$0.eventID] = seen[$0.eventID] ?? now }
        CockpitInboxHygieneClock.tileDialogSeen = seen
        let archived = CockpitInboxHygieneClock.tileDialogArchived.intersection(Set(dialogs.map(\.eventID)))
        CockpitInboxHygieneClock.tileDialogArchived = archived
        return inboxSnoozes(listed + CockpitInboxTileDialog.entries(
            dialogs, listed: listed, firstSeen: seen, archived: archived,
        ), deadlines: snoozeDeadlines)
    }
}
