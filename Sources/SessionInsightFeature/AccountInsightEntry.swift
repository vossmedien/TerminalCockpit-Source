import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// One account as `cockpit_accounts` lists it: no credentials, no paths, only what decides whether
/// the account takes automatic work.
public struct AccountInsightEntry: Codable, Equatable, Sendable {
    public var id: String
    public var alias: String
    /// codex, deepseek or claude.
    public var provider: String
    /// The work reserve in percent of the quota kept back; nil means off.
    public var reservePercent: Int?
    /// The lowest remaining share of the account's quota windows as last reported; nil when unknown.
    /// Always the account's own number: a model's own window never lowers it.
    public var remainingPercent: Int?
    /// The reserve currently holds the account from automatic work.
    public var reserveHolds: Bool
    /// Windows of single models as the provider names them (Claude's "Current week (<model>)"),
    /// still applying; nil when the account reports none. Older snapshots decode without it.
    public var modelWindows: [AccountModelWindowEntry]?
    /// Why the account takes no work at all right now: its provider refused work for lack of credit
    /// (HTTP 402, insufficient balance or quota) and no turn worked there since (TC#70). Nil when usable;
    /// older snapshots decode without it.
    public var unusableReason: String?
    /// Plan, login end, next quota reset and the user's hand-kept subscription end, as the account
    /// card shows them; nil when unknown. Older snapshots decode without them.
    public var plan: String?
    public var loginExpiresAt: Date?
    public var nextResetAt: Date?
    public var subscriptionEndsAt: Date?

    public init(
        id: String, alias: String, provider: String, reservePercent: Int?, remainingPercent: Int?,
        reserveHolds: Bool, modelWindows: [AccountModelWindowEntry]? = nil, unusableReason: String? = nil,
    ) {
        self.id = id
        self.alias = alias
        self.provider = provider
        self.reservePercent = reservePercent
        self.remainingPercent = remainingPercent
        self.reserveHolds = reserveHolds
        self.modelWindows = modelWindows
        self.unusableReason = unusableReason
    }
}

/// One model's own quota window: it holds only sessions of that model, never the whole account.
public struct AccountModelWindowEntry: Codable, Equatable, Sendable {
    /// The name as the provider reports it, e.g. the model shown in Claude's model picker.
    public var model: String
    public var remainingPercent: Int
    public var resetsAt: Date?

    public init(model: String, remainingPercent: Int, resetsAt: Date?) {
        self.model = model
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
    }
}
