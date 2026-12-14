import CoreDomain
import Foundation
import OrchestrationFeature

/// The answer way of the chain, replaceable in tests: whether the answer went in.
@MainActor
enum CockpitYoloAnswerDelivery {
    static var override: (@MainActor (CockpitQuestion, String) async -> Bool)?
}

extension CockpitRootView {
    /// The answer chain of YOLO mode (W10): after the owner's grace it answers every open question that
    /// is not critical, also when the orchestrator is paused or the lead stopped. It never unpauses the
    /// orchestrator and starts nothing. A question the user ever snoozed stays theirs for good. Until it
    /// answers, the question it will answer rings nowhere (`yoloHoldsAttention`).
    func runYoloAnswerChain(now: Date = Date()) {
        let ledger = CockpitYoloAnswerLedger.shared
        // A snooze counts also while the chain rests: YOLO off, STOP or the launch hold. A question one read
        // missed has not closed yet: its verdict and grace stay (`ClosedQuestionTracker`).
        let present = questionCenter.all + questionCenter.closures.tracked
        ledger.retain(present)
        ledger.markUserOwned(present.filter { yoloUserSnoozed($0, now: now) })
        guard let orchestration, orchestration.state.settings.confirmsYesNoAutomatically,
              !recoveryDecisionGate.holdsAutomaticWork, !CockpitGlobalStopPolicy.shared.isStopped
        else {
            ledger.pauseClock()
            return
        }
        let open = questionCenter.all.filter { yoloStillAsks($0, now: now) }
        let grace = CockpitYoloAnswerPolicy.grace()
        let steps = ledger.plan(open, now: now) { question, since in
            guard let session = workspaceSessions.first(where: { $0.id == question.sessionID }),
                  !scopeStopped(session) else { return .userOnly }
            return CockpitYoloAnswerPolicy.verdict(
                question, askedAt: since, now: now, owner: yoloAnswerOwner(question.sessionID), grace: grace,
                publishingStrictly: isChatSession(question.sessionID), screen: yoloAnswerScreen(question),
            )
        }
        for step in steps {
            switch step.verdict {
            case let .critical(reason):
                leaveCriticalYoloQuestion(step.question, reason: reason, orchestration: orchestration)
            case let .answer(text, choice, reason):
                Task {
                    await yoloAnswer(
                        step, text: text, choice: choice, reason: reason, orchestration: orchestration, now: now,
                    )
                }
            case .userOnly, .wait:
                break
            }
        }
    }

    /// The question's owner, for its grace: a worker's lead, an external requester, a supervising
    /// orchestrator, or the user. A stopped or closed lead and a paused orchestrator answer nothing.
    func yoloAnswerOwner(_ sessionID: SessionID) -> CockpitYoloAnswerOwner {
        let links = CockpitYoloAnswerLedger.shared.workerLinks()
        if let link = links.links[sessionID] {
            guard let lead = workspaceSessions.first(where: { $0.id == link.parent }),
                  runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true
            else { return .unavailable(String(localized: "Lead läuft nicht", bundle: .main)) }
            return scopeStopped(lead) ? .unavailable(String(localized: "Lead gestoppt", bundle: .main)) : .lead
        }
        if links.externalLinks[sessionID] != nil {
            return .external
        }
        if let orchestration, orchestration.state.settings.enabled,
           orchestration.state.settings.selectedSessions.contains(where: { $0.sessionID == sessionID }) {
            return orchestration.isPaused
                ? .unavailable(String(localized: "Orchestrator pausiert", bundle: .main)) : .coordinator
        }
        return .user
    }

    /// Whether YOLO will answer the question after its grace: until then it rings nowhere, neither as a
    /// Mac banner nor on the iPhone or in Pling, and waits in no "Braucht dich" (W10: only what is
    /// critical reaches the user). A question the chain gave up, and one the user snoozed, are theirs.
    func yoloHoldsAttention(_ question: CockpitQuestion, now: Date) -> Bool {
        // The dialog it just answered, still on screen: no question of the user's (#160).
        let selection = CodexScreenActivity.shared.selections[question.sessionID]?.since
        if CockpitYoloAnswerLedger.shared.echoesAnswer(question, selectionSince: selection, now: now) {
            return true
        }
        guard let orchestration, orchestration.state.settings.confirmsYesNoAutomatically,
              !recoveryDecisionGate.holdsAutomaticWork, !CockpitGlobalStopPolicy.shared.isStopped,
              !questionCenter.isOwed(question), !CockpitYoloAnswerLedger.shared.leavesToUser(question),
              !questionCenter.isPresentationSnoozed(question, now: now),
              let session = workspaceSessions.first(where: { $0.id == question.sessionID }), !scopeStopped(session),
              CockpitYoloAnswerPolicy.answer(for: question, screen: yoloAnswerScreen(question)) != nil
        else { return false }
        return CockpitYoloAnswerPolicy.criticalReason(
            CockpitYoloAnswerPolicy.judgedText(question), publishingStrictly: isChatSession(question.sessionID),
        ) == nil
    }

    private func yoloStillAsks(_ question: CockpitQuestion, now: Date) -> Bool {
        !questionCenter.isOwed(question) && !questionCenter.wasAnswered(question, now: now)
            && !questionCenter.isDelivering(question.id) && !questionCenter.isPresentationSnoozed(question, now: now)
    }

    /// Snoozed by the user here, or on the iPhone or in Pling (the Inbox disposition). A question the
    /// Inbox has no disposition for yet is no snoozed one.
    private func yoloUserSnoozed(_ question: CockpitQuestion, now: Date) -> Bool {
        if questionCenter.isPresentationSnoozed(question, now: now) {
            return true
        }
        guard let source = inboxQuestionOccurrence(question),
              let disposition = automation?.inboxProjection.item(for: source)?.disposition
        else { return false }
        return disposition.snoozedUntil != nil
    }

    /// The tile's name for the timeline: the project alone does not say which of its tiles asked.
    func yoloTileTitle(_ question: CockpitQuestion) -> String? {
        workspaceSessions.first { $0.id == question.sessionID }
            .map { WorkspaceSessionTitles.tileTitle($0, orchestration: orchestration) }
    }

    private func yoloAnswerScreen(_ question: CockpitQuestion) -> String? {
        guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning
        else { return nil }
        return runtime.lifecycle.liveScreenText
    }

    /// Answers like YOLO's own confirmations, never as the user's words: a dialog's option is pressed,
    /// anything else typed with `recordAsUser: false` (no held reply, no Jev lesson). Only a delivered
    /// answer is recorded with its reason; a question the chain gives up says so in the timeline.
    private func yoloAnswer(
        _ step: CockpitYoloAnswerLedger.Step, text: String, choice: String, reason: String,
        orchestration: OrchestrationController, now: Date,
    ) async {
        let ledger = CockpitYoloAnswerLedger.shared, question = step.question, clock = Date()
        let covered = yoloCoveredSelection(question)
        guard questionCenter.all.contains(where: { CockpitYoloAnswerLedger.key($0) == step.key }),
              yoloStillAsks(question, now: Date()), !CockpitGlobalStopPolicy.shared.isStopped else {
            ledger.finish(step, .gaveUp)
            return
        }
        let delivered = if let override = CockpitYoloAnswerDelivery.override {
            await override(question, text)
        } else {
            await deliverYoloAnswer(question, text: text)
        }
        if delivered {
            // On the loop's clock, by which the next reads of its screen are judged (`echoesAnswer`).
            let answeredAt = now.addingTimeInterval(Date().timeIntervalSince(clock))
            ledger.finish(step, .answered, now: answeredAt)
            ledger.noteAnswered(question, covering: covered, at: answeredAt)
            CockpitOrchestrationLog.logger.notice("yolo chain answered \(question.project, privacy: .public)")
            await orchestration.noteInChat(CockpitYoloAnswerRecord.answered(
                question, choice: choice, reason: reason, tile: yoloTileTitle(question),
            ))
        } else if ledger.finish(step, .retry), questionCenter.question(id: question.id) != nil {
            CockpitOrchestrationLog.logger.error("yolo chain gave up on \(question.project, privacy: .public)")
            await orchestration.noteInChat(CockpitYoloAnswerRecord.gaveUp(question, tile: yoloTileTitle(question)))
        }
    }

    /// Since when the selection on the session's screen stood that its answered question hid from the
    /// desk; nil when there is none or it shows as a card of its own (`echoesAnswer`).
    private func yoloCoveredSelection(_ question: CockpitQuestion) -> Date? {
        let shown = questionCenter.desk.contains { other in
            other.sessionID == question.sessionID && other.occurrenceID == nil
                && (other.origin == .screenSelection || other.origin == .hiddenList)
        }
        return shown ? nil : CodexScreenActivity.shared.selections[question.sessionID]?.since
    }

    /// How YOLO's answer arrives in the session, to tell it from the user's own turn: a Codex async reply
    /// lands wrapped as a question reply, not as these words, so it is noted like a key press (#166).
    nonisolated static func yoloAutomaticInput(_ question: CockpitQuestion, text: String) -> String? {
        switch question.route {
        case .openOnly, .codexAsync: nil
        default: text
        }
    }

    private func deliverYoloAnswer(_ question: CockpitQuestion, text: String) async -> Bool {
        guard question.route == .openOnly, !isAPIQuestion(question) else {
            // Typed like the user's words, it is still no turn of theirs (`OrchestrationUserTurn`).
            let typed = Self.yoloAutomaticInput(question, text: text)
            OrchestrationAutomaticInputs.shared.note(typed, in: question.sessionID)
            // A console question takes its option by number, its words would be free text.
            let answer = isAPIQuestion(question) ? yoloOptionNumber(question, label: text) ?? text : text
            let delivered = await deliverQuestionConfirmed(question, text: answer, recordAsUser: false)
            if !delivered {
                OrchestrationAutomaticInputs.shared.forget(typed, in: question.sessionID)
            }
            return delivered
        }
        // The same dialog stays on screen a moment after the key: one press per page (`CockpitYoloApprovals`).
        guard let option = yoloDialogChoice(question, label: text),
              CockpitYoloApprovals.shouldPress(question), pressInTerminal(question, option)
        else { return false }
        OrchestrationAutomaticInputs.shared.note(nil, in: question.sessionID)
        questionCenter.noteInput(to: question.sessionID)
        if !question.dialogContinues {
            questionCenter.resolve(question)
        }
        return true
    }

    /// The terminal option for a declared dialog option: by its place on the page, else by its words.
    private func yoloDialogChoice(_ question: CockpitQuestion, label: String) -> TerminalChoice? {
        if let number = yoloOptionNumber(question, label: label).flatMap(Int.init) {
            return question.choices.first { $0.number == number }
        }
        return TerminalChoicePage.matchingChoice(label, in: question.choices)
    }

    /// The declared option's number on the page on screen, as `deliverAPIQuestionDialog` sends it.
    private func yoloOptionNumber(_ question: CockpitQuestion, label: String) -> String? {
        guard let dialog = question.dialog, case let .step(index)? = question.dialogPage,
              let place = dialog.steps[index].options.firstIndex(where: { $0.label == label })
        else { return nil }
        return String(place + 1)
    }
}

/// The timeline lines of the answer chain: what was asked, by which tile, the answer and why.
enum CockpitYoloAnswerRecord {
    static func answered(_ question: CockpitQuestion, choice: String, reason: String, tile: String? = nil) -> String {
        String(
            localized: """
            **Automatisch beantwortet (YOLO)** · \(asker(question, tile: tile)): „\(excerpt(question))“ → \(choice) \
            · Grund: \(reason)
            """,
            bundle: .main,
        )
    }

    static func critical(_ question: CockpitQuestion, reason: String, tile: String? = nil) -> String {
        String(
            localized: """
            **Bleibt bei dir (YOLO beantwortet nicht)** · \(asker(question, tile: tile)): „\(excerpt(question))“ \
            · Grund: \(reason)
            """,
            bundle: .main,
        )
    }

    static func gaveUp(_ question: CockpitQuestion, tile: String? = nil) -> String {
        String(
            localized: """
            **Bleibt bei dir (YOLO-Antwort kam nicht an)** · \(asker(question, tile: tile)): \
            „\(excerpt(question))“
            """,
            bundle: .main,
        )
    }

    static func asker(_ question: CockpitQuestion, tile: String?) -> String {
        guard let tile, !tile.isEmpty, tile != question.asker else { return question.asker }
        return question.asker + " · " + tile
    }

    /// What was asked in the question's own words: the dialog's page (or all its pages), else the asking
    /// paragraph of its text; the screen only for a selection that says nothing else, without its frame.
    static func excerpt(_ question: CockpitQuestion) -> String {
        var asked = ""
        if let dialog = question.dialog {
            asked = if case let .step(index)? = question.dialogPage {
                dialog.steps[index].question
            } else {
                dialog.steps.map(\.question).joined(separator: " · ")
            }
        }
        if asked.isEmpty {
            asked = CockpitQuestionText(question.completeText, dropsOptionLines: true).ask
        }
        if asked.isEmpty || CockpitQuestionText.statusLines.contains(asked) {
            asked = CockpitYoloAnswerPolicy.withoutTerminalFrame(question.choiceContext)
        }
        let text = asked.replacingOccurrences(of: "\n", with: " ")
        return text.count > 220 ? String(text.prefix(220)) + " …" : text
    }
}
