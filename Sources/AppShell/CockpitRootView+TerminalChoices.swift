import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// Adds the selection a session's terminal shows right now, so a question can be answered
    /// with the same options as buttons instead of opening the session.
    func withTerminalChoices(_ questions: [CockpitQuestion]) -> [CockpitQuestion] {
        questions.map { question in
            if case .codexAsync = question.route {
                return question
            }
            guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning
            else { return question }
            if isAPIQuestion(question) {
                return apiQuestionCard(question)
            }
            var question = question
            // The live screen: a tile scrolled up must not hide the selection waiting below.
            let screen = runtime.lifecycle.liveScreenText
            let card = TerminalChoicePage.card(on: screen)
            question.choices = card.choices
            question.freeTextChoice = card.freeText
            question.choicePrompt = card.prompt
            if question.occurrenceID != nil {
                if let step = TerminalChoiceParser.codexInputStep(in: screen) {
                    question.dialogOccurrenceKey = step.counter
                } else if let page = question.dialogPage {
                    question.dialogOccurrenceKey = switch page {
                    case let .step(index): "step:\(index)"
                    case .review: "review"
                    }
                }
            }
            if !card.choices.isEmpty {
                question.choiceContext = screen.split(separator: "\n").suffix(25).joined(separator: "\n")
            }
            return question
        }
    }

    /// The answer words sent through a bound project lead's journal when the user picks a choice button (TC#331).
    nonisolated static func leadChoiceText(_ choice: TerminalChoice) -> String {
        let label = choice.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "\(choice.number)" : label
    }

    /// Whether a choice button on `question` should go through the bound project lead's input journal
    /// (`CockpitLeadAnswerJournal`) instead of pressing keys in the terminal (TC#331).
    func routesChoiceToLeadJournal(_ question: CockpitQuestion, _ choice: TerminalChoice) -> Bool {
        !choice.isCheckbox && choice.number != TerminalChoice.advance.number
            && !CockpitUserChannel.agentAnswers(question.sessionID)
            && leadBindingTakingNote(question) != nil
    }

    /// Presses the option's number in the session's terminal, as the user would, or routes a bound
    /// project lead's choice button through `CockpitLeadAnswerJournal` without terminal keystrokes (TC#331).
    @discardableResult
    func chooseInTerminal(_ question: CockpitQuestion, _ choice: TerminalChoice) -> Bool {
        chooseInTerminalIfOffered(question, choice)
    }

    /// Returns whether the choice went out; only a pressed or journal-routed option counts as the user's choice.
    @discardableResult
    func chooseInTerminalIfOffered(_ question: CockpitQuestion, _ choice: TerminalChoice) -> Bool {
        if routesChoiceToLeadJournal(question, choice) {
            let text = Self.leadChoiceText(choice)
            Task { @MainActor in
                _ = await deliverQuestionConfirmed(question, text: text, recordAsUser: true)
            }
            return true
        }
        guard pressInTerminal(question, choice) else { return false }
        refreshQuestionsSoon()
        // "Weiter" answers nothing; Jev learns from the options the user ticked or picked.
        if choice.number != TerminalChoice.advance.number {
            settleJev(question, choice: choice)
        }
        return true
    }

    /// Presses the option without recording it as the user's choice; YOLO presses through this.
    /// Returns whether a key went out: a dialog that changed takes none.
    @discardableResult
    func pressInTerminal(_ question: CockpitQuestion, _ choice: TerminalChoice) -> Bool {
        if case .codexAsync = question.route {
            return false
        }
        guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning
        else { return false }
        let screen = runtime.lifecycle.liveScreenText
        guard TerminalChoiceParser.stillOffers(
            choice, from: question.choices, screen: screen, prompt: question.choicePrompt,
        ) else {
            CockpitOrchestrationLog.logger
                .notice("choice not pressed in \(question.project, privacy: .public): dialog changed")
            return false
        }
        guard let source = workspaceSessions.first(where: { $0.id == question.sessionID }) else { return false }
        let processID = runtime.lifecycle.processIdentifier
        let inputGeneration = runtime.lifecycle.userInputGeneration
        let stillCurrent: @MainActor @Sendable () -> Bool = {
            runtimeStore.runtime(for: question.sessionID) === runtime && runtime.lifecycle.isRunning
                && runtime.lifecycle.processIdentifier == processID
                && runtime.lifecycle.userInputGeneration == inputGeneration
                && workspaceSessions.contains { $0.id == source.id && $0.accountID == source.accountID
                    && $0.threadID == source.threadID && $0.permissions == source.permissions
                }
        }
        if choice.number == TerminalChoice.advance.number, TerminalChoiceParser.freeTextFieldHasFocus(in: screen) {
            return advanceFromTextField(runtime.lifecycle, isCurrent: stillCurrent)
        }
        let grant = ClaudeComputerUsePrompt.dialog(in: screen)
        // A Computer Use grant whose Return is still pending takes no second key from anyone.
        guard grant == nil || !ClaudeComputerUsePrompt.confirming.contains(question.sessionID) else { return false }
        let codexStep = TerminalChoiceParser.codexInputStep(in: screen)
        guard CockpitQuestionChoiceSending.send(
            TerminalChoicePage.keys(for: choice, on: screen), isCurrent: stillCurrent, submit: runtime.lifecycle.send,
        ) else { return false }
        if choice.number == ClaudeComputerUsePrompt.allow, grant?.allowSelected == false {
            ClaudeComputerUsePrompt.confirmAllow(question.sessionID, runtime.lifecycle, isCurrent: stillCurrent)
            return true
        }
        // Bytes do not close or mark the question answered; the native observation does.
        guard let codexStep else { return true }
        scheduleCodexSelectionSubmit(runtime.lifecycle, step: codexStep, isCurrent: stillCurrent)
        return true
    }

    private func scheduleCodexSelectionSubmit(
        _ lifecycle: TerminalLifecycleController, step: (counter: String, question: String),
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
    ) {
        // Codex's input request moves its cursor on a number and submits on Enter ("enter to submit
        // answer"); the same step still on screen after the number takes the Enter.
        Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard isCurrent(),
                  let now = TerminalChoiceParser.codexInputStep(in: lifecycle.liveScreenText),
                  now == step
            else { return }
            _ = CockpitQuestionChoiceSending.send(
                Data("\r".utf8), isCurrent: isCurrent, submit: lifecycle.send,
            )
        }
    }

    /// From a multi-select page's text field → only moves the text cursor; Down reaches the Next
    /// row, and Enter goes out only once the cursor stands there (verified live on 2.1.284).
    private func advanceFromTextField(
        _ lifecycle: TerminalLifecycleController, isCurrent: @escaping @MainActor () -> Bool,
    ) -> Bool {
        guard CockpitQuestionChoiceSending.send(
            Data([0x1B, 0x5B, 0x42]), isCurrent: isCurrent, submit: lifecycle.send,
        ) else { return false }
        Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard isCurrent(), TerminalChoiceParser.cursorOnNextRow(in: lifecycle.liveScreenText) else {
                CockpitOrchestrationLog.logger.notice("Weiter not confirmed: cursor not on the Next row")
                return
            }
            _ = CockpitQuestionChoiceSending.send(Data("\r".utf8), isCurrent: isCurrent, submit: lifecycle.send)
        }
        return true
    }
}
