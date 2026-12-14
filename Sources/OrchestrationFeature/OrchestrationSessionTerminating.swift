import CoreDomain

/// Explicit session closure, after its terminal has ended. App shutdown only detaches.
/// A failed identity/ownership check throws and preserves the unverified native process.
public protocol OrchestrationSessionTerminating: Sendable {
    func closeSession(accountID: AccountID, sessionID: SessionID) async throws
    func closeSession(accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID) async throws
}

public extension OrchestrationSessionTerminating {
    func closeSession(accountID: AccountID, sessionID: SessionID, historyAccountID _: AccountID) async throws {
        try await closeSession(accountID: accountID, sessionID: sessionID)
    }
}
