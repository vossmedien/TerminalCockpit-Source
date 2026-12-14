import Foundation

/// A user-confirmed console balance for exactly one existing API budget account. Display metadata
/// only: it does not authorize API work, report provider availability or alter native credits.
public struct OpenAIAPIManualBalance: Equatable, Sendable {
    public let accountID: AccountID
    public let amountUSD: Decimal
    public let confirmedAt: Date

    public init(accountID: AccountID, amountUSD: Decimal, confirmedAt: Date) throws {
        guard !amountUSD.isNaN, amountUSD >= 0 else { throw OpenAIAPIManualBalanceError.invalidAmount }
        guard confirmedAt.timeIntervalSince1970.isFinite else {
            throw OpenAIAPIManualBalanceError.invalidConfirmationTime
        }
        self.accountID = accountID
        self.amountUSD = amountUSD
        self.confirmedAt = confirmedAt
    }

    /// Every explicit confirmation creates a new timestamp, including an unchanged amount.
    public static func confirm(
        text: String, accountID: AccountID, at date: Date = Date(),
    ) throws -> OpenAIAPIManualBalance {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = text.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(parts.count), parts.allSatisfy({
            !$0.isEmpty && $0.allSatisfy { "0123456789".contains($0) }
        }), let amount = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")) else {
            throw OpenAIAPIManualBalanceError.invalidAmount
        }
        return try .init(accountID: accountID, amountUSD: amount, confirmedAt: date)
    }
}

public enum OpenAIAPIManualBalanceError: Error, Equatable, Sendable {
    case invalidAmount
    case invalidConfirmationTime
    case wrongAccount
}
