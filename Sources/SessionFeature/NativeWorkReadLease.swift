import CodexAPI
import CoreDomain

/// An existing original backend, retained through a read and its later effect boundary.
/// Frontend process identity stays separate and must be rechecked by the caller.
public struct NativeWorkReadLease: Sendable {
    public let sessionID: SessionID
    public let accountID: AccountID
    public let historyAccountID: AccountID
    public let threadID: String
    public let runtimeIdentifier: String
    private let validation: @Sendable () async throws -> Void
    private let readSnapshot: @Sendable () async throws -> CodexNativeWorkSnapshot?

    public init(
        sessionID: SessionID, accountID: AccountID, historyAccountID: AccountID, threadID: String,
        runtimeIdentifier: String, validateBinding: @escaping @Sendable () async throws -> Void,
        readSnapshot: @escaping @Sendable () async throws -> CodexNativeWorkSnapshot?,
    ) {
        self.sessionID = sessionID
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.threadID = threadID
        self.runtimeIdentifier = runtimeIdentifier
        validation = validateBinding
        self.readSnapshot = readSnapshot
    }

    public func validateBinding() async throws {
        try await validation()
    }

    public func snapshot() async throws -> CodexNativeWorkSnapshot? {
        try await validateBinding()
        let work = try await readSnapshot()
        try await validateBinding()
        guard let work, work.matches(
            accountID: accountID, historyAccountID: historyAccountID, threadID: threadID,
            runtimeIdentifier: runtimeIdentifier,
        ), work.isFresh() else { return nil }
        return work
    }

    func validating(_ check: @escaping @Sendable () async throws -> Void) -> Self {
        .init(
            sessionID: sessionID, accountID: accountID, historyAccountID: historyAccountID, threadID: threadID,
            runtimeIdentifier: runtimeIdentifier,
            validateBinding: {
                try await check()
                try await validation()
                try await check()
            }, readSnapshot: readSnapshot,
        )
    }
}
