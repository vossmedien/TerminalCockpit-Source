import CoreDomain
import Foundation
import OrchestrationFeature

@MainActor
extension CockpitRootView {
    /// A question remains open until its reply has reached the native session or worker path.
    func deliverQuestionConfirmed(
        _ question: CockpitQuestion, text: String, recordAsUser: Bool,
        actionID: UUID = UUID(), stillCurrent callerIsCurrent: @escaping @MainActor () -> Bool = { true },
        execution: CockpitCompanionExecution? = nil,
    ) async -> Bool {
        let stillCurrent: @MainActor () -> Bool = { callerIsCurrent() && (execution?.isCurrent ?? true) }
        guard stillCurrent() else { return false }
        guard !questionCenter.wasAnswered(question) else {
            CockpitQuestionDelivery.note(actionID, CockpitQuestionDelivery.answeredAlreadyText, .handled)
            return false
        }
        // While Claude's hook waits on this AskUserQuestion: one hook answer, never keys (TC#267).
        if recordAsUser, let hooked = answerDialogThroughHook(question, text: text, actionID: actionID) {
            return hooked
        }
        // One written answer for every question of a dialog goes out with its submit, as the card's form.
        if recordAsUser, let answers = wholeDialogAnswers(question, text: text) {
            return await submitWholeDialog(question, answers: answers, text: text, actionID: actionID)
        }
        guard CockpitQuestionInFlight.ids.insert(question.id).inserted else {
            CockpitQuestionDelivery.note(actionID, CockpitQuestionDelivery.inFlightText, .handled)
            return false
        }
        CockpitQuestionDelivery.actions[question.id] = actionID
        defer { CockpitQuestionDelivery.actions[question.id] = nil }
        questionCenter.beginDelivery(question, automatic: !recordAsUser)
        // Typing may wait minutes for a free input line; the iPhone learns at once that it arrived.
        Task { await publishQuestionsToCompanion() }
        let delivered = await deliver(
            question, text: text, recordAsUser: recordAsUser, actionID: actionID, stillCurrent: stillCurrent,
            execution: execution,
        )
        CockpitQuestionInFlight.ids.remove(question.id)
        // The user's words are not lost: the card comes back with them and says so. The coordinator's
        // answer that came first is no failure of theirs, and the question closes with it.
        let handled = CockpitAnswerRace.coordinatorAnsweredFirst(actionID)
        questionCenter.endDelivery(question, unsentText: delivered || !recordAsUser || handled ? nil : text)
        if !delivered, recordAsUser, !handled {
            let route = question.routeName
            CockpitOrchestrationLog.logger.error(
                "answer for \(question.project, privacy: .public) not delivered (\(route, privacy: .public))",
            )
        }
        return delivered
    }

    private func deliver(
        _ question: CockpitQuestion, text: String, recordAsUser: Bool, actionID: UUID,
        stillCurrent: @escaping @MainActor () -> Bool, execution: CockpitCompanionExecution?,
    ) async -> Bool {
        guard await coordinatorLeavesAnswer(question, actionID: actionID), stillCurrent(),
              execution?.isCurrent ?? true else { return false }
        // Only the user's own reply to a dialog chooses an option by name. YOLO's "ja" would skip its
        // approval guards (blocklist, sensitive, Jev), and an answer to the coordinator or a
        // delegation belongs to them, not to the list on the session's screen.
        if recordAsUser, question.route == .openOnly, !isAPIQuestion(question),
           let chosen = chooseNamedOption(question, text: text) {
            return chosen
        }
        let accepted = await deliverQuestionRoute(
            question, text: text, recordAsUser: recordAsUser, actionID: actionID,
            stillCurrent: stillCurrent, execution: execution,
        )
        guard accepted else {
            noteQuestionDeliveryFallback(question, actionID: actionID)
            return false
        }
        settleAcceptedQuestion(
            question,
            text: text,
            recordAsUser: recordAsUser,
            stillCurrent: stillCurrent,
            execution: execution,
        )
        return true
    }

    private func deliverQuestionRoute(
        _ question: CockpitQuestion, text: String, recordAsUser: Bool, actionID: UUID,
        stillCurrent: @escaping @MainActor () -> Bool, execution: CockpitCompanionExecution?,
    ) async -> Bool {
        switch question.route {
        case let .orchestration(taskID):
            await deliverOrchestrationAnswer(taskID: taskID, text: text, actionID: actionID, execution: execution)
        case .terminal:
            // The user's answer to a lead's prose question goes in through the lead binding (TC#147).
            if recordAsUser, !CockpitUserChannel.agentAnswers(question.sessionID),
               let binding = leadBindingTakingNote(question) {
                await answerLeadQuestion(question, text: text, binding: binding)
            } else {
                await deliverTerminalAnswer(
                    question, text: text, recordAsUser: recordAsUser, stillCurrent: stillCurrent,
                )
            }
        case .codexAsync:
            await deliverAsyncQuestionAnswer(
                question,
                text: text,
                actionID: actionID,
                execution: execution,
            )
        case .openOnly:
            await deliverDialogAnswer(
                question, text: text, recordAsUser: recordAsUser, actionID: actionID, stillCurrent: stillCurrent,
            )
        case let .delegation(id):
            await deliverDelegationAnswer(
                id: id,
                text: text,
                actionID: actionID,
                stillCurrent: stillCurrent,
                execution: execution,
            )
        case .goalWait:
            await deliverGoalWaitAnswer(question, text: text, recordAsUser: recordAsUser, stillCurrent: stillCurrent)
        }
    }

    private func settleAcceptedQuestion(
        _ question: CockpitQuestion, text: String, recordAsUser: Bool, stillCurrent: @MainActor () -> Bool,
        execution: CockpitCompanionExecution?,
    ) {
        // Acceptance remains acceptance; a stale local binding must not settle its successor.
        guard stillCurrent(), execution?.isCurrent ?? true else { return }
        settleAnswered(question)
        if recordAsUser {
            settleJev(question, answer: text)
        }
    }

    /// A reply naming an offered option ("2", "Bier") chooses it, from a notification too; `nil`
    /// when it names none.
    private func chooseNamedOption(_ question: CockpitQuestion, text: String) -> Bool? {
        guard let match = TerminalChoicePage.matchingChoice(text, in: question.choices) else { return nil }
        guard chooseInTerminalIfOffered(question, match) else { return false }
        // A tick leaves the multi-select page open for more ticks and "Weiter".
        if !match.isCheckbox, !question.dialogContinues {
            questionCenter.resolve(question)
        }
        return true
    }

    /// A dialog takes words through its free-text option; without a list on screen they go in like
    /// a typed reply, through the session's guarded typing slot, which waits while a dialog is open.
    private func deliverDialogAnswer(
        _ question: CockpitQuestion, text: String, recordAsUser: Bool, actionID: UUID,
        stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        if isAPIQuestion(question) {
            return await deliverAPIQuestion(question, text: text, stillCurrent: stillCurrent)
        }
        if question.freeTextChoice != nil {
            return await deliverDialogFreeText(question, text: text, actionID: actionID, stillCurrent: stillCurrent)
        }
        // A dialog whose list is out of view takes nothing from here: typed words would land in it.
        guard question.choices.isEmpty, !question.question.contains(TerminalChoicePage.hiddenListPrompt) else {
            CockpitQuestionDelivery.note(actionID, Self.freeTextMissingText)
            return false
        }
        return await deliverTerminalAnswer(question, text: text, recordAsUser: recordAsUser, stillCurrent: stillCurrent)
    }

    private func deliverOrchestrationAnswer(
        taskID: OrchestrationTaskID, text: String, actionID: UUID, execution: CockpitCompanionExecution?,
    ) async -> Bool {
        guard let orchestration else { return false }
        return await orchestration.answerUserQuestion(
            taskID: taskID,
            text: text,
            actionID: actionID,
            authorize: execution?.authorize,
        )
    }

    /// The user's own words go over the tile's user channel; anything else, a tile without one and an
    /// automatic answer, goes through the guarded typing slot. Sent once, never typed on top.
    private func deliverAnswerText(
        _ text: String, into sessionID: SessionID, recordAsUser: Bool, waitsOnDialog: Bool, instructionID: String?,
        stillWanted: @escaping () -> Bool,
    ) async throws {
        if recordAsUser {
            switch await relayUserAnswer(text, to: sessionID, stillWanted: stillWanted) {
            case .sent: return
            case .undelivered: throw SessionInputUndelivered()
            case .typed: break
            }
        }
        // An inbox answer's attempt waits briefly; its receipt waits on durably (TC#133).
        let deadline = CockpitInboxAnswerQueue.attemptDeadline ?? CockpitSessionInputs.answerDeadline
        try await typeWhenFree(
            text, into: sessionID, deadline: deadline, waitsOnDialog: waitsOnDialog,
            instructionID: instructionID, stillWanted: stillWanted,
        )
    }

    /// Waits while the user types, but only as long as the question still stands on the same page:
    /// answered in the terminal meanwhile, the card's words are not typed into the next turn. A
    /// dialog's answer does not wait for the dialog to close, it was meant for that dialog.
    private func deliverTerminalAnswer(
        _ question: CockpitQuestion, text: String, recordAsUser: Bool, stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        let answeredThere = CockpitAnsweredThere()
        let wanted = answerStillWanted(question, text: text, answeredThere: answeredThere)
        do {
            try await deliverAnswerText(
                text, into: question.sessionID, recordAsUser: recordAsUser, waitsOnDialog: question.route != .openOnly,
                instructionID: question.typingInstructionID, stillWanted: { stillCurrent() && wanted() },
            )
            // The coordinator's escalation of this question, or one its round still works out, is answered.
            orchestration?.noteUserAnswered(sessionID: question.sessionID)
            return true
        } catch {
            noteAnswerFailure(question, error, answeredThere: answeredThere.value)
            return false
        }
    }

    private func deliverGoalWaitAnswer(
        _ question: CockpitQuestion, text: String, recordAsUser: Bool, stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        let sessionID = question.sessionID
        // Written to in the tile since: the goal wait was answered there, nothing is typed on top.
        let answeredThere = CockpitAnsweredThere()
        guard let wait = CockpitClaudeGoalWaits.wait(for: sessionID),
              !wait.isManual,
              let session = workspaceSessions.first(where: { $0.id == sessionID && $0.isClaudeSession }),
              wait.matches(session),
              let runtime = runtimeStore.runtime(for: sessionID), runtime.lifecycle.isRunning
        else { return false }
        let binding = SessionGoalBinding(session)
        let process = runtime.lifecycle.processIdentifier
        let bindingIsCurrent: @MainActor @Sendable () -> Bool = {
            stillCurrent() && CockpitClaudeGoalWaits.wait(for: sessionID) == wait
                && runtimeStore.runtime(for: sessionID) === runtime && runtime.lifecycle.isRunning
                && runtime.lifecycle.processIdentifier == process
                && workspaceSessions.contains { binding.matches($0) && $0.permissions == session.permissions }
        }
        let stillWanted: @MainActor @Sendable () -> Bool = {
            bindingIsCurrent()
                && answerStillWanted(question, text: text, samePage: false, answeredThere: answeredThere)()
        }
        do {
            try await resumeBoundClaudeGoal(wait, in: session, removeWait: false, stillWanted: stillWanted)
            let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !answer.isEmpty, answer != CockpitClaudeGoalWaits.resumeAnswer {
                try await deliverAnswerText(
                    answer, into: sessionID, recordAsUser: recordAsUser, waitsOnDialog: true,
                    instructionID: question.typingInstructionID, stillWanted: stillWanted,
                )
            }
            guard bindingIsCurrent() else { throw SessionInputNotWanted() }
            CockpitClaudeGoalWaits.set(nil, for: sessionID)
            return true
        } catch {
            // Answered in the tile: the wait is over there too, and its card must not stay.
            if answeredThere.value, bindingIsCurrent() {
                CockpitClaudeGoalWaits.set(nil, for: sessionID)
            }
            noteAnswerFailure(question, error, answeredThere: answeredThere.value)
            return false
        }
    }
}
