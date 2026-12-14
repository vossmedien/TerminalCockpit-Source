import CoreDomain
import Foundation

/// One quota window of an account as last reported: the plan's five-hour or weekly window, or a
/// model's own week (`model` is matched inside the model ID, ignoring case, like Claude's
/// "Current week (Fable)").
public struct QuotaWindow: Equatable, Sendable {
    public let remainingPercent: Double
    public let resetsAt: Date?
    public let durationMinutes: Int?
    public let model: String?

    public init(remainingPercent: Double, resetsAt: Date?, durationMinutes: Int?, model: String? = nil) {
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.durationMinutes = durationMinutes
        self.model = model
    }

    func holds(_ modelID: String) -> Bool {
        guard let model else { return true }
        return !model.isEmpty && modelID.localizedCaseInsensitiveContains(model)
    }

    /// A window whose reset has passed is full again, even before the provider reports anew.
    func remaining(now: Date) -> Double {
        resetsAt.map { $0 <= now } == true ? 100 : remainingPercent
    }
}

/// An account a worker may run on, with what the selection needs to know about it.
public struct RegistryAccount: Equatable, Sendable {
    public let id: AccountID
    public let provider: String
    public let alias: String
    /// API billing runs only when the account is named (user decision 17.10.2026).
    public let isAPI: Bool
    /// The share kept back for the user's own work; at or below it the account takes no worker.
    public let reservePercent: Double
    /// The user's work reserve currently holds the account.
    public let reserved: Bool
    /// Paid credits keep an exhausted window usable (Codex).
    public let hasCredits: Bool
    /// The model IDs this account's catalog lists; empty: not known yet, nothing is confirmed.
    public let models: Set<String>
    public let windows: [QuotaWindow]
    /// Remaining share at or below which the account takes no new automatic start: its switch group's
    /// threshold (19.10.2026), so a worker does not begin where its session would have to move on.
    public let switchThresholdPercent: Double

    public init(
        id: AccountID, provider: String, alias: String, isAPI: Bool = false, reservePercent: Double = 0,
        reserved: Bool = false, hasCredits: Bool = false, models: Set<String>, windows: [QuotaWindow],
        switchThresholdPercent: Double = 0,
    ) {
        self.id = id
        self.provider = provider
        self.alias = alias
        self.isAPI = isAPI
        self.reservePercent = reservePercent
        self.reserved = reserved
        self.hasCredits = hasCredits
        self.models = models
        self.windows = windows
        self.switchThresholdPercent = switchThresholdPercent
    }

    /// The same account offering only `models`, so a selection pairs it with nothing else.
    public func offering(_ models: Set<String>) -> Self {
        .init(
            id: id, provider: provider, alias: alias, isAPI: isAPI, reservePercent: reservePercent,
            reserved: reserved, hasCredits: hasCredits, models: models, windows: windows,
            switchThresholdPercent: switchThresholdPercent,
        )
    }

    /// The same account with `windows` as its quota windows.
    public func counting(_ windows: [QuotaWindow]) -> Self {
        .init(
            id: id, provider: provider, alias: alias, isAPI: isAPI, reservePercent: reservePercent,
            reserved: reserved, hasCredits: hasCredits, models: models, windows: windows,
            switchThresholdPercent: switchThresholdPercent,
        )
    }
}

/// Live availability per account and model. Exhausted models drop out and come back by themselves
/// once their window's reset time has passed.
public enum ModelAvailability {
    /// The tightest window that holds `model`, or nil while no window is known.
    public static func remaining(_ account: RegistryAccount, model: String, now: Date) -> Double? {
        account.windows.filter { $0.holds(model) }.map { $0.remaining(now: now) }.min()
    }

    /// Quota above the account's reserve, in percentage points; nil while unconfirmed.
    public static func headroom(_ account: RegistryAccount, model: String, now: Date) -> Double? {
        remaining(account, model: model, now: now).map { $0 - account.reservePercent }
    }

    /// When the used-up windows holding `model` reset, if any is used up now.
    public static func exhaustedUntil(_ account: RegistryAccount, model: String, now: Date) -> Date? {
        let used = account.windows.filter { $0.holds(model) && $0.remaining(now: now) <= 0 }
        guard !used.isEmpty else { return nil }
        return used.compactMap(\.resetsAt).max() ?? .distantFuture
    }

    /// A confirmed rest at or below the account's switch threshold: no new automatic start there.
    public static func isAtSwitchThreshold(_ account: RegistryAccount, model: String, now: Date) -> Bool {
        guard account.switchThresholdPercent > 0, let rest = remaining(account, model: model, now: now) else {
            return false
        }
        return rest <= account.switchThresholdPercent
    }

    /// Whether a worker on `model` may start on the account now. A reserve whose windows have all
    /// reset since it was set no longer holds the account.
    public static func isAvailable(_ account: RegistryAccount, model: String, now: Date) -> Bool {
        let low = account.windows.filter { $0.holds(model) && $0.remainingPercent <= account.reservePercent }
        let reserveHolds = account.reserved && (low.isEmpty || low.contains { $0.remaining(now: now) < 100 })
        guard !reserveHolds else { return false }
        guard let headroom = headroom(account, model: model, now: now) else { return true }
        return headroom > 0 || account.hasCredits
    }

    /// The reset of the account's longest window holding `model`, when it falls within `horizon`:
    /// what is left of it then is lost, so it should be used first.
    public static func expiring(
        _ account: RegistryAccount, model: String, now: Date, horizon: TimeInterval,
    ) -> Date? {
        let longest = account.windows.filter { $0.holds(model) }
            .max { ($0.durationMinutes ?? 0) < ($1.durationMinutes ?? 0) }
        guard let reset = longest?.resetsAt, reset > now, reset.timeIntervalSince(now) <= horizon else { return nil }
        return reset
    }
}
