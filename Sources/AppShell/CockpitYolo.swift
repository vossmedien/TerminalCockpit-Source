import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// The questions the user sees, after YOLO took its share. Whether a question closed is judged
    /// from all of them: one YOLO answered is still on screen, and its answered mark must hold.
    func refreshQuestionCenter(now: Date = Date()) {
        let current = currentQuestions(now: now), continued = hookContinuedQuestions()
        // A question its goal's hook carried on goes to the desk once, as owed; nothing confirms it.
        questionCenter.update(questionsAfterYolo(current) + continued, present: current + continued, now: now)
        runYoloAnswerChain(now: now)
        // Board items that wait for the user keep their first-seen time like questions (stable `askedAt`).
        CockpitCompanion.shared.noteQuestions(
            Set(current.map(\.id)).union(CockpitBoardWaitingQuestions.ids(CockpitBoardOverviewSource.shared.entries)),
            now: now,
        )
    }

    /// YOLO: clear yes/no questions are confirmed with "ja", approvals the terminal shows as a
    /// selection with their agreeing first option; both are noted in the timeline. Only the rest
    /// reaches "Braucht dich". With Jev live, Jev's verdict replaces the word lists; a pending verdict
    /// holds the question briefly, a missing one falls back to them.
    func questionsAfterYolo(_ questions: [CockpitQuestion]) -> [CockpitQuestion] {
        // The launch hold answers nothing by itself: every question stays with the user.
        guard !recoveryDecisionGate.holdsAutomaticWork else { return questions }
        let remaining = questionsAfterComputerUseGrants(questions).filter { question in
            guard let choice = OrchestrationYoloPolicy.extraThoughtKeepWaiting(question) else { return true }
            guard CockpitYoloApprovals.canPress(question) else { return false }
            guard pressInTerminal(question, choice) else { return true }
            CockpitYoloApprovals.notePressed(question)
            OrchestrationAutomaticInputs.shared.note(nil, in: question.sessionID)
            CockpitOrchestrationLog.logger.notice("kept waiting on Codex extra-thought dialog")
            return false
        }
        // A Codex protocol approval is judged by its own command (`codexApprovalProbe`), as YOLO reads it.
        consultJev(on: remaining.map { codexApprovalProbe($0)?.probe ?? $0 })
        guard let orchestration, orchestration.state.settings.confirmsYesNoAutomatically else { return remaining }
        CockpitYoloAnswerDispatch.retain(remaining)
        let settings = orchestration.state.settings
        return remaining.filter {
            shouldPresentAfterYolo($0, settings: settings, orchestration: orchestration)
        }
    }

    private func shouldPresentAfterYolo(
        _ question: CockpitQuestion, settings: OrchestrationSettings, orchestration: OrchestrationController,
    ) -> Bool {
        // A failed delegation's card is for the user: YOLO or Jev never answer it, whatever it quotes.
        if question.origin == .delegation {
            return true
        }
        // A question the agent asks through its question tool is the user's decision: neither an option
        // nor a typed "ja" may answer it, also when the selection was not read and only the form shows.
        if AgentQuestionForm.leavesToUser(question, screen: yoloLiveScreen(question)) {
            return true
        }
        // A Computer Use grant is the user's unless the session runs in bypass mode (granted above):
        // neither an option nor a typed "ja" may answer it.
        if ClaudeComputerUsePrompt.isGrant(question) {
            return true
        }
        // Production, deploy, infrastructure, pushes to main and publishing are the user's, whatever
        // Jev or the word lists say; in a project-independent chat any publishing wording is. The question
        // and its dialog count, option descriptions included; the status line below, which names the
        // branch, does not. A multi-select page stays with the user: a digit only ticks, and YOLO
        // ticked the first box again and again (1192).
        if CockpitYoloAnswerDispatch.failed.contains(question.id)
            || OrchestrationProtectedGround.concerns(
                question.question, publishingStrictly: isChatSession(question.sessionID),
            )
            || yoloDialogIsProtected(question)
            || question.choices.contains(where: \.isCheckbox) {
            return true
        }
        if let held = yoloPermissionWithoutKeys(question, settings: settings, orchestration: orchestration) {
            return held
        }
        switch yoloApproval(question, settings: settings) {
        case let .confirm(choice?, note):
            // The same dialog stays on screen for a moment after the key; press it once.
            guard CockpitYoloApprovals.shouldPress(question) else { return false }
            // A press that did not go out leaves the question with the user, and claims nothing.
            guard pressInTerminal(question, choice) else { return true }
            // The session records it like the user's own answer; it answers no decision of theirs.
            OrchestrationAutomaticInputs.shared.note(nil, in: question.sessionID)
            let tile = yoloTileTitle(question)
            let record = OrchestrationYoloPolicy.record(of: question, choice: choice, tile: tile) + note
            Task { await orchestration.noteInChat(record) }
            return false
        case .hold:
            return false
        case .confirm(nil, _), .none:
            break
        }
        return shouldPresentAutoConfirmation(question, settings: settings, orchestration: orchestration)
    }

    /// TC#270: a permission card without keys is never confirmed by a key or a typed "ja". A Claude dialog only the
    /// terminal holds stays with the user; a Codex approval YOLO would confirm by its policy, its command included,
    /// is answered over the app-server protocol, bound to its live request, and returns to the user otherwise.
    private func yoloPermissionWithoutKeys(
        _ question: CockpitQuestion, settings: OrchestrationSettings, orchestration: OrchestrationController,
    ) -> Bool? {
        if question.question.contains(PermissionDialog.terminalFallbackNotice) {
            return true
        }
        guard let probed = codexApprovalProbe(question) else { return nil }
        let (probe, approval, session) = probed
        if OrchestrationProtectedGround.concerns(
            approval.summary, publishingStrictly: isChatSession(question.sessionID),
        ) {
            return true
        }
        let step = yoloApproval(probe, settings: settings)
        if case .hold = step {
            return false
        }
        guard case let .confirm(choice?, note) = step, choice.number == 1 else { return true }
        // Each live request is answered once, also when another request asks the same command.
        var pressKey = question
        pressKey.choiceContext = approval.occurrenceID
        guard CockpitYoloApprovals.shouldPress(pressKey) else { return false }
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let record = OrchestrationYoloPolicy.record(of: probe, choice: choice, tile: yoloTileTitle(question)) + note
        Task {
            let outcome = await answerCodexProtocolPermission(approval, session: session, choice: choice, label: label)
            // An answer that did not go out, or went unconfirmed, leaves the card with the user.
            guard outcome.applied else {
                CockpitYoloAnswerDispatch.failed.insert(question.id)
                return
            }
            OrchestrationAutomaticInputs.shared.note(nil, in: question.sessionID)
            await orchestration.noteInChat(record)
        }
        return false
    }

    /// A Codex approval card the protocol answers, with the options and command YOLO's approval policy reads.
    private func codexApprovalProbe(_ question: CockpitQuestion)
        -> (probe: CockpitQuestion, approval: CodexNativePendingApproval, session: WorkspaceSession)? {
        guard question.source == .codexApproval,
              let session = workspaceSessions.first(where: { $0.id == question.sessionID }),
              let approval = openCodexApproval(for: session) else { return nil }
        var probe = question
        probe.choices = PermissionDialog.options
        probe.choiceContext = [question.choiceContext, approval.summary].filter { !$0.isEmpty }.joined(separator: "\n")
        return (probe, approval, session)
    }

    private func yoloLiveScreen(_ question: CockpitQuestion) -> String? {
        guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning
        else { return nil }
        return runtime.lifecycle.liveScreenText
    }

    private func yoloDialogIsProtected(_ question: CockpitQuestion) -> Bool {
        guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning,
              let dialog = TerminalChoiceParser.dialogText(in: runtime.lifecycle.liveScreenText)
        else { return false }
        // A chat's dialog gets the strict check too, before a terminal approval or Jev could press it.
        return OrchestrationProtectedGround.concerns(dialog, publishingStrictly: isChatSession(question.sessionID))
    }

    private func shouldPresentAutoConfirmation(
        _ question: CockpitQuestion, settings: OrchestrationSettings, orchestration: OrchestrationController,
    ) -> Bool {
        // A selection dialog is answered by its options, through the approval guards above; a typed
        // "ja" would land in its text field and answer past them.
        if question.route == .openOnly, !question.choices.isEmpty {
            return true
        }
        switch yoloConfirms(question, settings: settings) {
        case let .confirm(_, note):
            // The coordinator answers a supervised session's question first; YOLO's "ja" is the fallback.
            guard !questionCenter.wasAnswered(question), !yoloWaitsForCoordinator(question) else { return false }
            guard CockpitYoloAnswerDispatch.pending.insert(question.id).inserted else { return false }
            let record = OrchestrationYoloPolicy.record(of: question, tile: yoloTileTitle(question)) + note
            let answer = OrchestrationYoloPolicy.answer
            // Typed like the user's words, it is still no turn of theirs (`OrchestrationUserTurn`).
            OrchestrationAutomaticInputs.shared.note(answer, in: question.sessionID)
            Task {
                let delivered = await deliverQuestionConfirmed(question, text: answer, recordAsUser: false)
                CockpitYoloAnswerDispatch.pending.remove(question.id)
                if delivered {
                    await orchestration.noteInChat(record)
                } else {
                    OrchestrationAutomaticInputs.shared.forget(answer, in: question.sessionID)
                    CockpitYoloAnswerDispatch.failed.insert(question.id)
                }
            }
            return false
        case .hold:
            return false
        case .none:
            return true
        }
    }
}

@MainActor
private enum CockpitYoloAnswerDispatch {
    static var pending = Set<String>()
    static var failed = Set<String>()

    static func retain(_ questions: [CockpitQuestion]) {
        failed.formIntersection(questions.map(\.id))
    }
}

extension OrchestrationYoloPolicy {
    /// The timeline line for an automatic confirmation: what was asked in the question's own words,
    /// not the terminal's frame around it, and by which tile (#160).
    static func record(of question: CockpitQuestion, choice: TerminalChoice? = nil, tile: String? = nil) -> String {
        let asker = CockpitYoloAnswerRecord.asker(question, tile: tile)
        let excerpt = CockpitYoloAnswerRecord.excerpt(question)
        guard let choice else {
            return String(
                localized: "**Automatisch bestätigt (YOLO)** · \(asker): „\(excerpt)“ → Ja", bundle: .main,
            )
        }
        return String(
            localized: "**Automatisch bestätigt (YOLO)** · \(asker): „\(excerpt)“ → \(choice.label)",
            bundle: .main,
        )
    }
}
