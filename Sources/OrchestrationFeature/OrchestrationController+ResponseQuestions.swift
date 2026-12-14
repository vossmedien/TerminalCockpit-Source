import CoreDomain
import Foundation

public extension OrchestrationController {
    /// The settle before a supervised session's question reaches the user; the coordinator has it at
    /// once. It replaced a two-minute grace in which the coordinator delivered none of its 15 answers
    /// (30.09.2026). The same for Claude and Codex sessions (ADR 0025).
    nonisolated static let questionSettle: TimeInterval = 10

    /// Questions a session asked at the end of its reply to a cockpit message, as long as neither
    /// the user nor the coordinator has sent that session anything since and the user did not answer
    /// it in the session. They reach the user after the settle, like a question in the terminal.
    func responseQuestions(
        now: Date = Date(), grace: TimeInterval = questionSettle,
    ) -> [OrchestrationUserQuestion] {
        latestDecisionsByTask.compactMap { taskID, decision in
            let askedAt = userAnswers.replyCompletedAt[decision.actionID] ?? decision.updatedAt
            guard now.timeIntervalSince(askedAt) >= grace,
                  !userAnswers.answeredReplies.contains(decision.actionID),
                  let question = Self.pendingQuestion(in: decision),
                  let task = state.tasks.first(where: { $0.id == taskID }), !task.isArchived,
                  let sessionID = task.responsibleSession?.sessionID
            else { return nil }
            var open = OrchestrationUserQuestion(
                taskID: taskID, sessionID: sessionID, question: question, askedAt: askedAt,
            )
            open.isReply = true
            return open
        }
    }

    /// The journal entry whose question an answer to `taskID` replies to, so it joins that thread.
    func questionDecisionID(for taskID: OrchestrationTaskID) -> UUID? {
        latestDecisionsByTask[taskID].flatMap { Self.pendingQuestion(in: $0) != nil ? $0.id : nil }
    }
}

extension OrchestrationController {
    var latestDecisionsByTask: [OrchestrationTaskID: OrchestrationDecision] {
        state.journal.reduce(into: [:]) { latest, decision in
            if latest[decision.taskID].map({ $0.createdAt < decision.createdAt }) ?? true {
                latest[decision.taskID] = decision
            }
        }
    }

    /// A complete response whose closing lines ask something; bounded for popups and notifications.
    static func pendingQuestion(in decision: OrchestrationDecision) -> String? {
        guard decision.responseComplete == true,
              let response = decision.response?.trimmingCharacters(in: .whitespacesAndNewlines),
              !response.isEmpty
        else { return nil }
        let closingLines = response.split(whereSeparator: \.isNewline).suffix(6)
        guard closingLines.contains(where: { $0.contains("?") }) else { return nil }
        return String(response.suffix(600))
    }
}
