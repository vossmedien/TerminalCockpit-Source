import Foundation

public struct OrchestrationAccountReserve: Codable, Equatable, Identifiable, Sendable {
    public let accountID: AccountID
    public var remainingPercent: Int
    /// Explicit authorization to consume already owned native Codex credits. Never buys credits.
    public var allowsExistingCredits: Bool?

    public var id: AccountID {
        accountID
    }

    public init(accountID: AccountID, remainingPercent: Int = 20, allowsExistingCredits: Bool = false) {
        self.accountID = accountID
        self.remainingPercent = remainingPercent
        self.allowsExistingCredits = allowsExistingCredits ? true : nil
    }
}
