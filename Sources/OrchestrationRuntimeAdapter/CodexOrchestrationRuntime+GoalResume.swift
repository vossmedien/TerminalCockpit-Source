import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

public extension CodexOrchestrationRuntime {
    func reactivatePausedGoal(for context: OrchestrationSessionContext) async throws -> Bool {
        try await reactivatePausedGoal(for: context, origin: .automatic, authorize: {})
    }

    func reactivatePausedGoal(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await reactivatePausedGoal(for: context, origin: .automatic, authorize: authorize)
    }

    func reactivatePausedGoal(
        for context: OrchestrationSessionContext, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard let threadID = context.identity.threadID,
              attachedContexts[context.identity] == context else { throw OrchestrationError.notManaged }
        let connection = try await connection(for: context.identity.accountID)
        guard connection.endpoint.runtimeIdentifier == context.identity.runtimeIdentifier else {
            throw OrchestrationError.permissionChanged
        }
        guard let before = try await connection.client.readGoal(threadID: threadID) else { return false }
        // A usage-limited goal becomes resumable once its home signs in with a subscription
        // that has quota left; blocked, budget-limited and complete goals stay untouched.
        guard [.paused, .usageLimited].contains(before.status) else { return before.status == .active }
        guard try await validatedProfile(context.identity.accountID) == connection.profile else {
            throw OrchestrationError.permissionChanged
        }
        guard let current = try await connection.client.readGoal(threadID: threadID),
              current.createdAt == before.createdAt, current.objective == before.objective,
              current.tokenBudget == before.tokenBudget, [.paused, .usageLimited].contains(current.status)
        else { throw OrchestrationError.stale }
        try Task.checkCancellation()
        _ = try await connection.client.setGoalStatus(
            threadID: threadID,
            status: .active,
            origin: origin == .user ? .user : .automatic,
            authorize: authorize,
        )
        guard let after = try await connection.client.readGoal(threadID: threadID),
              after.status == .active, after.createdAt == before.createdAt,
              after.objective == before.objective, after.tokenBudget == before.tokenBudget
        else { throw OrchestrationError.stale }
        return true
    }
}
