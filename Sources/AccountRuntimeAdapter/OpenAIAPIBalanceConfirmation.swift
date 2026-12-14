import CoreDomain
import Foundation

/// The existing single OpenAI API budget account, separate from native Codex profile identities.
/// The legacy defaults already belong to this exact account; they are not copied to profiles.
public enum OpenAIAPIBalanceConfirmation {
    public static let accountID = AccountID(rawValue: UUID(uuid: (
        0x6E, 0x1A, 0x3C, 0x5B, 0x0B, 0x7E, 0x4F, 0x43,
        0x9D, 0x1E, 0x3F, 0x0C, 0x8B, 0x5E, 0x1A, 0x04,
    )))
    public static let amountKey = "cockpit.budget.openai.amount"

    public static func read(defaults: UserDefaults = .standard) -> OpenAIAPIManualBalance? {
        guard let text = defaults.string(forKey: amountKey),
              let date = defaults.object(forKey: amountKey + ".date") as? Date else { return nil }
        return try? OpenAIAPIManualBalance.confirm(text: text, accountID: accountID, at: date)
    }

    /// An explicit action, not an on-disappear autosave. Identical amounts renew the timestamp.
    @discardableResult
    public static func confirm(
        text: String, at date: Date = Date(), defaults: UserDefaults = .standard,
    ) throws -> OpenAIAPIManualBalance {
        let value = try OpenAIAPIManualBalance.confirm(text: text, accountID: accountID, at: date)
        defaults.set(NSDecimalNumber(decimal: value.amountUSD).stringValue, forKey: amountKey)
        defaults.set(value.confirmedAt, forKey: amountKey + ".date")
        return value
    }

    public static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: amountKey)
        defaults.removeObject(forKey: amountKey + ".date")
    }
}
