/// Existing Codex usage credits, distinct from currency balances reported by API providers.
/// Availability and the balance representation come directly from the native server.
public struct CodexUsageCredits: Codable, Equatable, Sendable {
    public let hasCredits: Bool
    public let unlimited: Bool
    public let balance: String?

    public init(hasCredits: Bool, unlimited: Bool, balance: String?) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance
    }

    /// Native availability is authoritative; balance is a display string, not a currency amount.
    public var permitsWork: Bool {
        hasCredits || unlimited
    }
}
