import CodexAPI
import CodexRuntime
import CoreDomain
import OrchestrationFeature

extension OrchestrationRuntimeRouter: OrchestrationSessionSleeping, OrchestrationSpawnAdmissionConfiguring,
    CodexHostStartAdmissionConfiguring {
    public func sleepSession(
        context: OrchestrationSessionContext, completedTurnID: String, expectedGoal: CodexThreadGoalSnapshot?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionSleepOutcome {
        guard await !claude.manages(context.identity), await !cli.manages(context.identity),
              let sleeping = codex as? any OrchestrationSessionSleeping else { throw OrchestrationError.notManaged }
        return try await sleeping.sleepSession(
            context: context, completedTurnID: completedTurnID, expectedGoal: expectedGoal, authorize: authorize,
        )
    }

    public func configurePersistentHostStartAdmission(
        _ provider: @escaping CodexHostStartAdmissionProvider,
    ) async {
        await (codex as? any CodexHostStartAdmissionConfiguring)?
            .configurePersistentHostStartAdmission(provider)
    }

    public func configureLocalSpawnAdmission(
        _ factory: @escaping @Sendable (AccountID, String) async throws -> (
            begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void,
        ),
    ) async {
        await (codex as? any OrchestrationSpawnAdmissionConfiguring)?.configureLocalSpawnAdmission(factory)
    }
}
