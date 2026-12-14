import ClaudeCLIAdapter
import CoreDomain
import CryptoKit
import Foundation
import ProjectFeature
import SessionFeature

extension CockpitClaudeAPIInput {
    private struct QuestionReply: Encodable {
        let instanceID: String
        let sessionID: String
        let question: ClaudeAPIQuestion
        let id: String
        let answerDigest: String
        let text: String

        enum CodingKeys: String, CodingKey {
            case instanceID = "instance_id", sessionID = "session_id", answerDigest = "answer_digest"
            case question, id, text
        }
    }

    static func sendQuestion(
        _ text: String, attempt: Attempt, store: WorkspaceSessionRuntimeStore, conditions: TypingConditions,
    ) async throws {
        guard let expected = conditions.apiQuestion, let question = expected.question,
              let step = conditions.apiQuestionStep,
              question.digest == SHA256.hash(data: Data(step.question.utf8))
              .map({ String(format: "%02x", $0) }).joined(),
              expected.instanceID == attempt.baseline.instanceID, question == attempt.baseline.question
        else { throw SessionInputNotWanted() }
        try validateQuestionAnswer(text, step: step)
        try await authorize(conditions)
        try requireNoUserInput(attempt.runtime, answeringQuestion: true)
        try attempt.validate(store)
        guard let current = attempt.read(), current.instanceID == expected.instanceID,
              current.question == question else { throw SessionInputNotWanted() }
        guard current.questionReady else { throw SessionInputNotReady() }
        let reply = QuestionReply(
            instanceID: current.instanceID.uuidString.lowercased(),
            sessionID: attempt.conversation.uuidString.lowercased(), question: question,
            id: attempt.answerID.uuidString.lowercased(), answerDigest: attempt.digest, text: text,
        )
        let frame = try JSONEncoder().encode(reply)
        attempts[attempt.runtime.sessionID] = attempt
        attempt.returned = true // Even a partial write is uncertain and may never be replayed.
        conditions.willSendBytes?()
        try attempt.runtime.lifecycle.send(Data("\u{1E}".utf8) + frame + Data("\r".utf8))
        try conditions.afterSuccessfulPaste?(attempt.runtime.lifecycle)
    }

    private static func validateQuestionAnswer(_ text: String, step: QuestionDialog.Step) throws {
        let parts = text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        // Match the console's numeric-selection syntax; everything else remains a free-text answer.
        guard parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy {
            $0.properties.numericType == .decimal || $0.properties.numericType == .digit
        } }) else { return }
        let numbers = parts.compactMap { part -> Int? in
            guard part.unicodeScalars.allSatisfy({ $0.properties.numericType == .decimal }) else { return nil }
            return Int(part.compactMap(\.wholeNumberValue).map { String($0) }.joined())
        }
        guard numbers.count == parts.count, numbers.allSatisfy({ $0 > 0 && $0 <= step.options.count }),
              numbers.count == 1 || step.multiSelect else {
            throw ClaudeMigrationError(
                "Ungültige Auswahl. Bitte eine angebotene Nummer oder eine eigene Antwort eingeben.",
            )
        }
    }

    static func confirmed(_ attempt: Attempt, by current: ClaudeAPIInputReceipt) -> Bool {
        if attempt.question != nil {
            return current.confirmsQuestion(attempt.answerID, digest: attempt.digest, after: attempt.baseline)
        }
        return current.confirms(attempt.digest, after: attempt.baseline)
    }

    static func requireNoUserInput(_ runtime: WorkspaceSessionRuntime, answeringQuestion: Bool = false) throws {
        guard answeringQuestion || !ClaudeDialogGuard.isOpen(
            runtime.sessionID,
            screen: runtime.lifecycle.liveScreenText,
        )
        else { throw ClaudeDialogOpenError() }
        guard !ClaudeUserInput.typedRecently(runtime.lifecycle.lastUserKeystroke) else {
            throw ClaudeUserTypingError()
        }
    }

    static func authorize(_ conditions: TypingConditions) async throws {
        try await conditions.check?()
        try await conditions.beforeInput?()
        try await conditions.check?()
        try await conditions.finalCheck?()
    }

    /// Older consoles have no page receipt. Their cards stay read-only instead of sending a marker blindly.
    static func questionCard(_ question: CockpitQuestion, input: ClaudeAPIInputReceipt?) -> CockpitQuestion {
        var card = question
        card.choices = []; card.freeTextChoice = nil; card.choicePrompt = nil; card.dialogOccurrenceKey = nil
        guard let input, let page = input.question, page.toolUseID == question.occurrenceID,
              let dialog = question.dialog, dialog.steps.indices.contains(page.index),
              page.digest == SHA256.hash(data: Data(dialog.steps[page.index].question.utf8))
              .map({ String(format: "%02x", $0) }).joined() else { return card }
        card.choicePrompt = dialog.steps[page.index].question
        card.dialogOccurrenceKey = "api:" + page.key(instance: input.instanceID)
        // AskUserQuestion accepts free text as well as option numbers; use the existing reply composer.
        card.freeTextChoice = TerminalChoice(
            number: dialog.steps[page.index].options.count + 1,
            label: "Type something.",
        )
        return card
    }
}

extension CockpitRootView {
    /// Text for a session's input line, through the guarded typing slot for both CLIs: it waits
    /// while the user types or left a draft and pastes as one block. Codex takes it only while no
    /// selection is open, where Return would pick the highlighted option instead of sending text.
    /// A Claude tile out of view confirms by its transcript, not by the mirror of its screen.
    /// A Claude tile out of view takes it only while provably idle, checked with the tile's lock
    /// held and before every Return (`outOfViewCheck`).
    func typeAnswer(_ text: String, into sessionID: SessionID, conditions: TypingConditions = .init()) async throws {
        guard let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle, lifecycle.isRunning else {
            throw SessionCommandUIError.runtimeUnavailable
        }
        let session = workspaceSessions.first { $0.id == sessionID }
        if session?.isClaudeSession != true,
           !TerminalChoiceParser.choices(in: lifecycle.liveScreenText).isEmpty {
            throw ClaudeDialogOpenError()
        }
        let receipt = conditions
            .submissionConfirmed ?? (conditions.beforeInput == nil && conditions.apiQuestion == nil ? session.flatMap {
                lifecycle.showsLiveScreen ? nil : transcriptReceipt(for: text, in: $0)
            } : nil)
        var checked = conditions
        if conditions.apiQuestion != nil {
            guard let session, ClaudeAccountsController.shared.isAPI(session.accountID),
                  runtimeStore.runtime(for: sessionID)?.accountID == session.accountID,
                  runtimeStore.runtime(for: sessionID)?.threadID == session.threadID
            else { throw SessionInputNotWanted() }
        }
        let readiness = conditions.apiQuestion == nil ? typingCheck(sessionID, and: conditions.check) : conditions.check
        checked.check = {
            try await readiness?()
            // Readiness may await an out-of-view observation; renew the caller's fence afterwards.
            try await conditions.finalCheck?()
        }
        try await Self.typeIntoClaude(
            text, sessionID: sessionID, store: runtimeStore, submissionConfirmed: receipt, conditions: checked,
        )
    }

    func isAPIQuestion(_ question: CockpitQuestion) -> Bool {
        question.route == .openOnly && workspaceSessions.contains {
            $0.id == question.sessionID && $0.isClaudeSession && ClaudeAccountsController.shared.isAPI($0.accountID)
        }
    }

    func apiQuestionCard(_ question: CockpitQuestion) -> CockpitQuestion {
        let session = workspaceSessions.first { $0.id == question.sessionID }
        guard let runtime = runtimeStore.runtime(for: question.sessionID),
              runtime.accountID == session?.accountID, runtime.threadID == session?.threadID,
              let conversation = runtime.threadID.flatMap(UUID.init(uuidString:)),
              let pid = runtime.lifecycle.processIdentifier, let birth = ProcessAncestry.startDate(of: pid)
        else { return CockpitClaudeAPIInput.questionCard(question, input: nil) }
        return CockpitClaudeAPIInput.questionCard(question, input: ClaudeUsageBridge.apiConsoleInput(
            tile: question.sessionID.rawValue, conversation: conversation, process: pid, startedAt: birth,
        ))
    }

    func deliverAPIQuestion(
        _ question: CockpitQuestion, text: String, stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        do {
            guard let session = workspaceSessions.first(where: { $0.id == question.sessionID }),
                  let runtime = runtimeStore.runtime(for: question.sessionID),
                  let generation = runtime.lifecycle.userInputGeneration,
                  let input = await claudeAPIConsoleInput(question.sessionID), let page = input.question,
                  let dialog = question.dialog, dialog.steps.indices.contains(page.index),
                  let key = question.dialogOccurrenceKey,
                  CockpitClaudeAPIInput.questionCard(question, input: input).dialogOccurrenceKey == key
            else { throw SessionInputNotWanted() }
            let binding = SessionGoalBinding(session)
            try await typeWhenFree(
                text, into: question.sessionID, deadline: CockpitSessionInputs.answerDeadline, waitsOnDialog: false,
                instructionID: question.typingInstructionID, apiQuestion: input,
                apiQuestionStep: dialog.steps[page.index],
                stillWanted: {
                    stillCurrent() && runtimeStore.runtime(for: session.id) === runtime
                        && runtime.lifecycle.userInputGeneration == generation
                        && ClaudeAccountsController.shared.isAPI(session.accountID) && workspaceSessions.contains {
                            binding.matches($0) && $0.permissions == session.permissions
                        }
                },
            )
            orchestration?.noteUserAnswered(sessionID: question.sessionID)
            return true
        } catch {
            noteAnswerFailure(question, error)
            return false
        }
    }

    func deliverAPIQuestionDialog(
        _ question: CockpitQuestion, answers: QuestionDialogAnswers, stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        guard let dialog = question.dialog, let initial = await claudeAPIConsoleInput(question.sessionID),
              let first = initial.question, first.index == answers.start,
              CockpitClaudeAPIInput.questionCard(question, input: initial).dialogOccurrenceKey == question
              .dialogOccurrenceKey
        else { return false }
        var card = question
        for index in dialog.steps.indices.dropFirst(answers.start) {
            guard stillCurrent(), let input = await claudeAPIConsoleInput(question.sessionID),
                  input.instanceID == initial.instanceID, input.question?.requestID == first.requestID,
                  input.question?.toolUseID == first.toolUseID, input.question?.index == index else { return false }
            card = CockpitClaudeAPIInput.questionCard(card, input: input)
            let answer = answers.answer(index)
            // Numeric selections preserve labels containing commas in a multi-select response.
            let text = answer.typed.isEmpty ? dialog.steps[index].options.enumerated().compactMap {
                answer.options.contains($0.element.label) ? String($0.offset + 1) : nil
            }.joined(separator: ",") : answer.typed
            guard await deliverAPIQuestion(card, text: text, stillCurrent: stillCurrent) else { return false }
        }
        return true
    }
}
