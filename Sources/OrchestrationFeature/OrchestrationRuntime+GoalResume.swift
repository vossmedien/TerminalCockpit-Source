import CodexAPI

public extension OrchestrationRuntime {
    /// Reactivates a paused native goal that was active before the Cockpit restarted its server.
    func reactivatePausedGoal(for _: OrchestrationSessionContext) async throws -> Bool {
        throw OrchestrationError.unavailable
    }

    func reactivatePausedGoal(
        for _: OrchestrationSessionContext, authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        throw OrchestrationError.unavailable
    }

    func reactivatePausedGoal(
        for context: OrchestrationSessionContext, origin _: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        try await reactivatePausedGoal(for: context, authorize: authorize)
    }
}
