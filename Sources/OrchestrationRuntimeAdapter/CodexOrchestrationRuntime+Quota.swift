import CoreDomain
import Foundation
import OrchestrationFeature

public extension CodexOrchestrationRuntime {
    func pauseGoalForQuota(
        for context: OrchestrationSessionContext,
        expectedGoalCreatedAt: Int64,
        authorize: @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard let threadID = context.identity.threadID,
              attachedContexts[context.identity] == context else { throw OrchestrationError.notManaged }
        let connection = try await connection(for: context.identity.accountID)
        guard connection.endpoint.runtimeIdentifier == context.identity.runtimeIdentifier else {
            throw OrchestrationError.permissionChanged
        }
        guard let before = try await connection.client.readGoal(threadID: threadID),
              before.status == .active else { return false }
        guard before.createdAt == expectedGoalCreatedAt else { throw OrchestrationError.stale }
        guard try await validatedProfile(context.identity.accountID) == connection.profile else {
            throw OrchestrationError.permissionChanged
        }
        try await authorize()
        try Task.checkCancellation()
        guard !isShutDown, attachedContexts[context.identity] == context,
              connections[context.identity.accountID]?.endpoint.runtimeIdentifier == context.identity.runtimeIdentifier
        else { throw OrchestrationError.notManaged }
        _ = try await connection.client.setGoalStatus(threadID: threadID, status: .paused, origin: .automatic)
        guard let after = try await connection.client.readGoal(threadID: threadID),
              after.status == .paused, after.createdAt == before.createdAt,
              after.objective == before.objective, after.tokenBudget == before.tokenBudget,
              after.tokensUsed >= before.tokensUsed, after.timeUsedSeconds >= before.timeUsedSeconds
        else { throw OrchestrationError.stale }
        return true
    }
}
