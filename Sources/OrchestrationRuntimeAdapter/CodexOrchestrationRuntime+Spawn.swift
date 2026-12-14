import CodexRuntime
import CoreDomain
import OrchestrationFeature

public typealias OrchestrationLocalSpawnAdmission = @Sendable (AccountID, String) async throws
    -> CodexLocalSpawnCallbacks
public typealias OrchestrationHostStartAdmission = @Sendable (AccountID, String) async throws
    -> CodexPersistentHostStartAdmission

extension CodexOrchestrationRuntime: OrchestrationSpawnAdmissionConfiguring,
    CodexHostStartAdmissionConfiguring {
    public func configureLocalSpawnAdmission(_ factory: @escaping OrchestrationLocalSpawnAdmission) {
        localSpawnAdmission = factory
    }

    public func configurePersistentHostStartAdmission(
        _ provider: @escaping CodexHostStartAdmissionProvider,
    ) {
        persistentHostStartAdmission = { _, generation in try await provider(generation) }
    }

    func localSpawnCallbacks(for accountID: AccountID) -> CodexLocalSpawnCallbackProvider? {
        guard let factory = localSpawnAdmission else { return nil }
        let scope = persistenceScope ?? "\(accountID.rawValue.uuidString)/coordinator"
        return { generation in try await factory(accountID, "\(scope)/\(generation)") }
    }

    func persistentHostStartAdmission(for accountID: AccountID) -> CodexHostStartAdmissionProvider? {
        guard let factory = persistentHostStartAdmission else { return nil }
        let scope = persistenceScope ?? "\(accountID.rawValue.uuidString)/coordinator"
        return { generation in try await factory(accountID, "\(scope)/\(generation)") }
    }
}
