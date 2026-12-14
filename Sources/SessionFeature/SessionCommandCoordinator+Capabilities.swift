import CodexAPI
import CoreDomain

public extension SessionCommandCoordinator {
    func runtimeCapabilities(accountID: AccountID) async throws -> SessionRuntimeCapabilitySnapshot? {
        guard let reader = try commander(for: accountID) as? any SessionRuntimeCapabilityReading else { return nil }
        let snapshot = try await reader.runtimeCapabilities()
        guard snapshot.accountID == accountID else { throw SessionCommandError.accountUnavailable }
        return snapshot
    }
}
