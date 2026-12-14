import CodexAPI

public protocol OrchestrationSessionSleeping: Sendable {
    func sleepSession(
        context: OrchestrationSessionContext, completedTurnID: String, expectedGoal: CodexThreadGoalSnapshot?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionSleepOutcome
}

public enum OrchestrationSessionSleepOutcome: Sendable {
    case ended
    case retainedShared
}
