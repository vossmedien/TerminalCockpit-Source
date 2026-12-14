import CodexAPI
import CoreDomain

public extension SessionCommandCoordinator {
    /// Nil when this account runtime does not expose a fresh native waiting occurrence.
    func nativeWaitingOccurrence(
        accountID: AccountID, threadID: String,
    ) async throws -> CodexNativeWaitingOccurrence? {
        guard let reader = try await threadCommander(
            accountID: accountID,
            threadID: threadID,
        ) as? any CodexNativeWaitingObserving else { return nil }
        return try await reader.nativeWaitingOccurrence(threadID: threadID)
    }

    func nativeWaitingSnapshot(
        accountID: AccountID, threadID: String,
    ) async throws -> CodexNativeWaitingSnapshot? {
        guard let reader = try await threadCommander(
            accountID: accountID,
            threadID: threadID,
        ) as? any CodexNativeWaitingObserving else { return nil }
        return try await reader.nativeWaitingSnapshot(threadID: threadID)
    }
}
