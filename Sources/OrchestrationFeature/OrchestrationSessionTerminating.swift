import CoreDomain

/// Explicit session closure, after its terminal has ended. App shutdown only detaches.
/// A failed identity/ownership check throws and preserves the unverified native process.
public protocol OrchestrationSessionTerminating: Sendable {
    func closeSession(accountID: AccountID, sessionID: SessionID) async throws
    /// The same, for a session whose native history lives in another account's storage: its retained
    /// backend runs with that storage, and a profile without it never proves ownership (817E67,
    /// 25.10.2026: "restart lock remains" for a tile on Caeli's history).
    func closeSession(accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID) async throws
}

public extension OrchestrationSessionTerminating {
    func closeSession(accountID: AccountID, sessionID: SessionID, historyAccountID _: AccountID) async throws {
        try await closeSession(accountID: accountID, sessionID: sessionID)
    }
}
