import CoreDomain
import Foundation

/// Everything the Cockpit can read about one account, in one shape for every provider: plan,
/// organization, login end, rate windows with their resets, credits and balances (ADR 0069).
///
/// It is built only from what the existing read-only sources already returned (`claude auth status`,
/// the Codex app-server, the provider balance readers); it never holds, logs or derives a key. A field
/// without a source stays nil and `missing` says why, so a reader never takes a gap for zero. The
/// subscription end has no provider source at all; its manual value belongs to the account settings.
public struct AccountInfoSnapshot: Codable, Equatable, Sendable {
    public enum Provider: String, Codable, Sendable {
        case claude
        case claudeAPI = "claude-api"
        case codex
        case deepseek
        case xai
        case opencode
        case antigravity

        public var runtimeProvider: RuntimeProviderID {
            switch self {
            case .claude, .claudeAPI: .claude
            case .codex: .codex
            case .deepseek: .deepSeek
            case .xai: .xAI
            case .opencode: .openCode
            case .antigravity: .antigravity
            }
        }
    }

    /// The facts `missing` can name. A key strategy leaves dictionary keys alone, so the raw values
    /// are written in snake case like the export's other keys.
    public enum Field: String, Codable, CaseIterable, Sendable {
        case plan
        case organization
        case loginExpiry = "login_expiry"
        case windows
        case credits
        case balance
        case subscriptionEnd = "subscription_end"
    }

    public struct Window: Codable, Equatable, Sendable {
        public let label: String
        public let usedPercent: Double
        public let windowMinutes: Int?
        public let resetsAt: Date?
        /// A plan limit binds the account; a model's own window is shown beside it.
        public let countsAsPlanLimit: Bool

        public init(label: String, usedPercent: Double, windowMinutes: Int?, resetsAt: Date?, countsAsPlanLimit: Bool) {
            self.label = label
            self.usedPercent = usedPercent
            self.windowMinutes = windowMinutes
            self.resetsAt = resetsAt
            self.countsAsPlanLimit = countsAsPlanLimit
        }
    }

    /// Codex' native credits; `balance` is the provider's display string, not an amount.
    public struct Credits: Codable, Equatable, Sendable {
        public let hasCredits: Bool
        public let unlimited: Bool
        public let balance: String?

        public init(hasCredits: Bool, unlimited: Bool, balance: String?) {
            self.hasCredits = hasCredits
            self.unlimited = unlimited
            self.balance = balance
        }
    }

    public struct Balance: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// Money left as the provider reports it.
            case prepaid
            /// Money spent in the current month, never money left.
            case spend
            /// A stand the user confirmed from the provider's console.
            case manual
            /// The cost Claude Code reported for its latest session on this account, read locally.
            case sessionCost = "session_cost"
        }

        public let kind: Kind
        public let currency: String
        public let total: Decimal
        public let granted: Decimal?
        public let toppedUp: Decimal?
        public let confirmedAt: Date?

        public init(
            kind: Kind, currency: String, total: Decimal, granted: Decimal? = nil, toppedUp: Decimal? = nil,
            confirmedAt: Date? = nil,
        ) {
            self.kind = kind
            self.currency = currency
            self.total = total
            self.granted = granted
            self.toppedUp = toppedUp
            self.confirmedAt = confirmedAt
        }

        private enum CodingKeys: String, CodingKey {
            case kind, currency, total, granted, toppedUp, confirmedAt
        }

        /// Amounts as decimal strings, as DeepSeek sends them: a JSON number turns 110.10 into a double.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(kind, forKey: .kind)
            try container.encode(currency, forKey: .currency)
            try container.encode(Self.text(total), forKey: .total)
            try container.encodeIfPresent(granted.map(Self.text), forKey: .granted)
            try container.encodeIfPresent(toppedUp.map(Self.text), forKey: .toppedUp)
            try container.encodeIfPresent(confirmedAt, forKey: .confirmedAt)
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = try container.decode(Kind.self, forKey: .kind)
            currency = try container.decode(String.self, forKey: .currency)
            total = try Self.amount(container.decode(String.self, forKey: .total), .total, container)
            granted = try container.decodeIfPresent(String.self, forKey: .granted)
                .map { try Self.amount($0, .granted, container) }
            toppedUp = try container.decodeIfPresent(String.self, forKey: .toppedUp)
                .map { try Self.amount($0, .toppedUp, container) }
            confirmedAt = try container.decodeIfPresent(Date.self, forKey: .confirmedAt)
        }

        private static let posix = Locale(identifier: "en_US_POSIX")

        private static func text(_ value: Decimal) -> String {
            NSDecimalNumber(decimal: value).description(withLocale: posix)
        }

        private static func amount(
            _ text: String, _ key: CodingKeys, _ container: KeyedDecodingContainer<CodingKeys>,
        ) throws -> Decimal {
            guard let value = Decimal(string: text, locale: posix), !value.isNaN else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "No amount")
            }
            return value
        }
    }

    public var accountID: String
    public var alias: String
    public var provider: Provider
    /// When this snapshot was put together; `usageFetchedAt` is when the provider last answered.
    public var capturedAt: Date
    public var usageFetchedAt: Date?
    public var plan: String?
    public var planTier: String?
    public var organizationName: String?
    public var organizationID: String?
    /// The provider's own account ID (Codex: the ChatGPT account), not an organization.
    public var providerAccountID: String?
    public var workspaceID: String?
    /// Shown in the app only; the agent export leaves it out.
    public var email: String?
    public var authMethod: String?
    public var apiProvider: String?
    /// Presence of a stored API key (stored, missing, unavailable); never the key.
    public var keyState: String?
    public var loginExpiresAt: Date?
    /// No provider reports it; always nil from the adapters.
    public var subscriptionEndsAt: Date?
    public var windows: [Window]
    public var credits: Credits?
    public var balances: [Balance]
    /// The provider's own verdict whether the balance still admits work (DeepSeek `is_available`).
    public var balanceAvailable: Bool?
    public var spendControlReached: Bool?
    public var ordinaryUsageAllowed: Bool?
    public var rateLimitReachedType: String?
    /// The usage read is past its freshness: the provider did not answer the last refresh.
    public var usageStale: Bool?
    /// Where the facts came from, as the readers name their source.
    public var sources: [String]
    /// Why a field is empty, keyed by `Field.rawValue`.
    public var missing: [String: String]

    /// The export runs through the snake-case strategies: "…ID" written as "…_id" reads back as
    /// "…Id", so those keys name that spelling and the file round-trips.
    private enum CodingKeys: String, CodingKey {
        case accountID = "accountId", organizationID = "organizationId"
        case providerAccountID = "providerAccountId", workspaceID = "workspaceId"
        case alias, provider, capturedAt, usageFetchedAt, plan, planTier, organizationName, email
        case authMethod, apiProvider, keyState, loginExpiresAt, subscriptionEndsAt, windows, credits
        case balances, balanceAvailable, spendControlReached, ordinaryUsageAllowed, rateLimitReachedType
        case usageStale, sources, missing
    }

    public init(accountID: String, alias: String, provider: Provider, capturedAt: Date) {
        self.accountID = accountID
        self.alias = alias
        self.provider = provider
        self.capturedAt = capturedAt
        windows = []
        balances = []
        sources = []
        missing = [:]
    }

    /// Records why `field` stays empty; a field that has a value never gets a reason.
    mutating func lacks(_ field: Field, _ reason: String) {
        missing[field.rawValue] = reason
    }

    /// The form `cockpit_accounts` passes on to agents: without the e-mail address, also where it
    /// hides in a personal organization's name ("someone@example.com's Organization").
    public var agentExport: AccountInfoSnapshot {
        var copy = self
        copy.email = nil
        if let name = organizationName, name.contains("@") {
            copy.organizationName = nil
            copy.lacks(.organization, "Persönliche Organisation; ihr Name enthält die E-Mail-Adresse.")
        }
        return copy
    }
}
