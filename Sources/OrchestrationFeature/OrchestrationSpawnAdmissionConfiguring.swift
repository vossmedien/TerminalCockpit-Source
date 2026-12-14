import CoreDomain

/// Forwards the callbacks of an existing reservation to the actual local spawn boundary.
public protocol OrchestrationSpawnAdmissionConfiguring: Sendable {
    func configureLocalSpawnAdmission(
        _ factory: @escaping @Sendable (AccountID, String) async throws -> (
            begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void,
        ),
    ) async
}
