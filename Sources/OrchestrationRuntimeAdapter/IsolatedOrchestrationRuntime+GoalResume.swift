import CodexAPI
import CoreDomain
import OrchestrationFeature

public extension IsolatedOrchestrationRuntime {
    func reactivatePausedGoal(for context: OrchestrationSessionContext) async throws -> Bool {
        try await existingRuntime(for: context.identity).reactivatePausedGoal(for: context)
    }

    func reactivatePausedGoal(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await existingRuntime(for: context.identity).reactivatePausedGoal(
            for: context, origin: .automatic, authorize: authorize,
        )
    }

    func reactivatePausedGoal(
        for context: OrchestrationSessionContext, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await existingRuntime(for: context.identity).reactivatePausedGoal(
            for: context, origin: origin, authorize: authorize,
        )
    }

    func pauseGoalForQuota(
        for context: OrchestrationSessionContext,
        expectedGoalCreatedAt: Int64,
        authorize: @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await existingRuntime(for: context.identity).pauseGoalForQuota(
            for: context, expectedGoalCreatedAt: expectedGoalCreatedAt, authorize: authorize,
        )
    }
}
