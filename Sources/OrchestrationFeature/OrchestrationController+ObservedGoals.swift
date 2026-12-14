import CoreDomain
import Foundation

/// A native goal read by the independent goal observer for exactly one session and thread.
public struct OrchestrationObservedGoal: Equatable, Sendable {
    public let accountID: AccountID
    public let sessionID: SessionID
    public let threadID: String
    public let objective: String
    public let createdAt: Int64?

    public init(accountID: AccountID, sessionID: SessionID, threadID: String, objective: String, createdAt: Int64?) {
        self.accountID = accountID
        self.sessionID = sessionID
        self.threadID = threadID
        self.objective = objective
        self.createdAt = createdAt
    }
}

public extension OrchestrationController {
    /// A session assignment without an order shows the native goal its own session already has,
    /// as a coordinator snapshot would once it supervises that session. Tasks that carry an order
    /// keep theirs; goal changes of supervised tasks stay with the coordinator snapshot.
    func adoptObservedNativeGoals(_ goals: [OrchestrationObservedGoal]) async {
        await bootstrap()
        guard didLoad else { return }
        var changed = false
        for goal in goals where !goal.objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let index = state.tasks.firstIndex(where: { task in
                guard !task.isArchived, task.hasNoOrder, let owner = task.responsibleSession else { return false }
                return owner.accountID == goal.accountID && owner.sessionID == goal.sessionID
                    && owner.threadID == goal.threadID
            }) else { continue }
            state.tasks[index].source = .init(
                kind: .nativeGoal, reference: "codex://thread/\(goal.threadID)/goal",
                goal: goal.objective, nativeGoalCreatedAt: goal.createdAt,
            )
            invalidateTaskInstruction(at: index)
            changed = true
        }
        guard changed else { return }
        generation += 1
        do { try await persist() } catch { fail(error) }
    }
}

extension OrchestrationTask {
    /// A bare session assignment: no goal text, criteria or linked workflow.
    var hasNoOrder: Bool {
        source.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && snapshot.completionCriteria.isEmpty && workflow == nil
    }
}
