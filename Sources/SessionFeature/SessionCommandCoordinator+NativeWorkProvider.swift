import CoreDomain

public extension SessionCommandCoordinator {
    /// Composition returns only an existing original backend; lookup must not start or resume one.
    func setNativeWorkProvider(
        _ provider: @escaping @Sendable (AccountID, AccountID, String, SessionID?) async throws -> NativeWorkReadLease?,
    ) {
        nativeWorkProviderRevision &+= 1
        nativeWorkProvider = provider
    }

    /// The caller retains this exact lease and validates it again immediately before an effect.
    func nativeWorkReadLease(
        accountID: AccountID, threadID: String, sessionID: SessionID? = nil,
    ) async throws -> NativeWorkReadLease? {
        let history = historyAccountID(for: accountID, threadID: threadID)
        let revision = nativeWorkProviderRevision
        guard let nativeWorkProvider,
              let lease = try await nativeWorkProvider(accountID, history, threadID, sessionID) else { return nil }
        try validateNativeWorkProvider(revision, accountID: accountID, historyID: history, threadID: threadID)
        guard lease.accountID == accountID, lease.historyAccountID == history, lease.threadID == threadID,
              !lease.runtimeIdentifier.isEmpty, sessionID == nil || lease.sessionID == sessionID else { return nil }
        return lease.validating {
            try await self.validateNativeWorkProvider(
                revision, accountID: accountID, historyID: history, threadID: threadID,
            )
        }
    }

    private func validateNativeWorkProvider(
        _ revision: UInt64, accountID: AccountID, historyID: AccountID, threadID: String,
    ) throws {
        guard revision == nativeWorkProviderRevision,
              historyAccountID(for: accountID, threadID: threadID) == historyID else {
            throw SessionCommandError.accountUnavailable
        }
    }
}
