import Foundation

/// Monetary API credit or reported spend with explicit provenance; it is not native Codex
/// credits, a percentage or a token allowance.
public struct AccountCreditBalance: Equatable, Sendable {
    public struct Amount: Equatable, Sendable {
        public let currency: String
        public let total: Decimal
        public let granted: Decimal
        public let toppedUp: Decimal

        public init(currency: String, total: Decimal, granted: Decimal, toppedUp: Decimal) {
            self.currency = currency
            self.total = total
            self.granted = granted
            self.toppedUp = toppedUp
        }
    }

    public let isAvailable: Bool
    public let amounts: [Amount]
    public let hasFundingBreakdown: Bool
    /// `false` for a provider in use whose API offers no balance to read: shown as such, never guessed.
    public let isQueryable: Bool
    /// The amounts are money spent in the current month, not money left (OpenAI's costs endpoint).
    public let isSpend: Bool
    public let provenance: AccountCreditBalanceProvenance

    public init(
        isAvailable: Bool, amounts: [Amount], hasFundingBreakdown: Bool = true, isQueryable: Bool = true,
        isSpend: Bool = false, provenance: AccountCreditBalanceProvenance = .providerReported,
    ) {
        self.isAvailable = isAvailable
        self.amounts = amounts
        self.hasFundingBreakdown = hasFundingBreakdown
        self.isQueryable = isQueryable
        self.isSpend = isSpend
        self.provenance = provenance
    }

    /// A provider whose balance only its console shows.
    public static let unqueryable = AccountCreditBalance(
        isAvailable: true, amounts: [], hasFundingBreakdown: false, isQueryable: false,
    )
}
