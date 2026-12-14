import CloudKit

extension CloudKitCompanionTransport {
    /// A single stalled CloudKit convenience call must release the mirror's single-flight tick.
    func withCloudKitDeadline<Result: Sendable>(
        _ body: @Sendable (CKDatabase) async throws -> Result,
    ) async throws -> Result {
        let configuration = CKOperation.Configuration()
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        return try await database.configuredWith(configuration: configuration, body: body)
    }
}
