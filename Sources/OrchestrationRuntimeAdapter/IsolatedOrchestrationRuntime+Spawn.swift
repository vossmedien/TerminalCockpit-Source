import CodexRuntime
import CoreDomain
import OrchestrationFeature

extension IsolatedOrchestrationRuntime: OrchestrationSpawnAdmissionConfiguring,
    CodexHostStartAdmissionConfiguring {
    public func configureLocalSpawnAdmission(_ factory: @escaping OrchestrationLocalSpawnAdmission) async {
        localSpawnAdmission = factory
        let active = Array(sessions.values) + [coordinator]
        for runtime in active {
            await runtime.configureLocalSpawnAdmission(factory)
        }
    }

    public func configurePersistentHostStartAdmission(
        _ provider: @escaping CodexHostStartAdmissionProvider,
    ) async {
        persistentHostStartAdmission = { _, generation in try await provider(generation) }
        let active = Array(sessions.values) + [coordinator]
        for runtime in active {
            await runtime.configurePersistentHostStartAdmission(provider)
        }
    }

    func evaluateClaude(
        accountID: AccountID, prompt: String, model: OrchestrationModelSelection,
        reads: OrchestrationCoordinatorReads, authorize: @escaping @Sendable () async throws -> Void,
        willDispatch: @escaping @Sendable () async throws -> Void = {},
    ) async throws -> OrchestrationAssessment {
        guard let factory = localSpawnAdmission else { throw OrchestrationError.unavailable }
        return try await claudeCoordinator.evaluate(
            prompt: prompt, model: model, reads: reads,
            localSpawnCallbacks: { generation in
                try await factory(accountID, "\(accountID.rawValue.uuidString)/claude-coordinator/\(generation)/0")
            }, authorize: authorize, willDispatch: willDispatch,
        )
    }
}
