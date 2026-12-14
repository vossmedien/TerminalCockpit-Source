import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

public extension AppServerSessionSource {
    func resumePausedThreadGoal(
        threadID: String, expectedGoal: CodexThreadGoalSnapshot, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        let client = try await appServerConnection()
        guard let goal = try await client.readGoal(threadID: threadID), goal.threadId == threadID,
              goal.createdAt == expectedGoal.createdAt, goal.objective == expectedGoal.objective,
              goal.tokenBudget == expectedGoal.tokenBudget else {
            throw CodexAppServerError.invalidMessage("native_goal_changed")
        }
        if goal.status == .active {
            return true
        }
        guard goal.status == .paused || goal.status == .usageLimited else { return false }
        return try await resumeSameGoal(
            goal, threadID: threadID, client: client, origin: origin, authorize: authorize,
        )
    }

    func pauseActiveThreadGoal(
        threadID: String, expectedGoal: CodexThreadGoalSnapshot,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        let client = try await appServerConnection()
        guard let before = try await client.readGoal(threadID: threadID),
              before.threadId == threadID, before.createdAt == expectedGoal.createdAt,
              before.objective == expectedGoal.objective, before.tokenBudget == expectedGoal.tokenBudget
        else { throw CodexAppServerError.invalidMessage("native_goal_changed") }
        if before.status == .paused {
            return true
        }
        guard [.active, .usageLimited].contains(before.status) else { return false }
        guard let current = try await client.readGoal(threadID: threadID),
              Self.isSameGoal(before, current), current.status == before.status
        else { throw CodexAppServerError.invalidMessage("native_goal_changed") }
        try Task.checkCancellation()
        let paused = try await client.setGoalStatus(
            threadID: threadID, status: .paused, origin: .user, authorize: authorize,
        )
        let confirmed: ThreadGoal? = if let paused {
            paused
        } else {
            try await client.readGoal(threadID: threadID)
        }
        guard let confirmed, Self.isSameGoal(current, confirmed), confirmed.status == .paused else {
            throw CodexAppServerError.invalidMessage("native_goal_pause_not_confirmed")
        }
        return true
    }

    func readThreadGoal(threadID: String) async throws -> CodexThreadGoalSnapshot? {
        let client = try await appServerConnection()
        guard let goal = try await client.readGoal(threadID: threadID) else { return nil }
        guard goal.threadId == threadID else {
            throw CodexAppServerError.invalidMessage("native_goal_thread_mismatch")
        }
        guard let state = CodexThreadGoalState(rawValue: goal.status.rawValue) else {
            throw CodexAppServerError.invalidMessage("unknown_native_goal_status")
        }
        return .init(objective: goal.objective, state: state, tokenBudget: goal.tokenBudget, createdAt: goal.createdAt)
    }

    /// Only a goal already paused by Codex (or by usage exhaustion) may be reactivated.
    /// No objective or budget is submitted, so the native goal identity and accounting remain intact.
    func resumePausedThreadGoal(
        threadID: String, origin: CodexGoalMutationOrigin,
    ) async throws -> Bool {
        try await resumePausedThreadGoal(threadID: threadID, origin: origin, authorize: {})
    }

    func resumePausedThreadGoal(
        threadID: String, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        let client = try await appServerConnection()
        guard let goal = try await client.readGoal(threadID: threadID) else { return false }
        guard goal.threadId == threadID else {
            throw CodexAppServerError.invalidMessage("native_goal_thread_mismatch")
        }
        switch goal.status {
        case .active:
            return true
        case .paused, .usageLimited:
            return try await resumeSameGoal(
                goal, threadID: threadID, client: client, origin: origin, authorize: authorize,
            )
        case .blocked, .budgetLimited, .complete:
            return false
        }
    }

    private func resumeSameGoal(
        _ goal: ThreadGoal, threadID: String, client: CodexAppServerClient,
        origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        // A different goal may have replaced this one while the first read was in flight.
        guard let beforeSet = try await client.readGoal(threadID: threadID),
              Self.isSameGoal(goal, beforeSet) else { return false }
        if beforeSet.status == .active {
            return true
        }
        guard beforeSet.status == .paused || beforeSet.status == .usageLimited else { return false }
        let resumed = try await client.setGoalStatus(
            threadID: threadID,
            status: .active,
            origin: origin == .user ? .user : .automatic,
            authorize: authorize,
        )
        let confirmed: ThreadGoal? = if let resumed {
            resumed
        } else {
            try await client.readGoal(threadID: threadID)
        }
        guard let confirmed, Self.isSameGoal(beforeSet, confirmed), confirmed.status == .active else {
            throw CodexAppServerError.invalidMessage("native_goal_resume_not_confirmed")
        }
        return true
    }

    internal static func isSameGoal(_ before: ThreadGoal, _ after: ThreadGoal) -> Bool {
        before.threadId == after.threadId
            && before.createdAt == after.createdAt
            && before.objective == after.objective
            && before.tokenBudget == after.tokenBudget
            && after.tokensUsed >= before.tokensUsed
            && after.timeUsedSeconds >= before.timeUsedSeconds
    }
}
