import CoreDomain
import Foundation

/// Spreads workers over all accounts of a provider (user decision 17.10.2026): first quota that
/// is unused and expires soon, else the largest rest; accounts close to their reserve come last and
/// API-billed accounts never, unless the request names one (the caller then passes only that one).
/// An account at or below its switch threshold takes no automatic start at all (19.10.2026).
public enum AccountBalancer {
    /// Resets within this horizon count as "expires soon".
    public static let horizon: TimeInterval = 24 * 3600
    /// Headroom above the reserve below which an account is spared, in percentage points.
    public static let sparingMargin = 10.0

    public enum Standing: Int, Comparable, Sendable {
        case expiringSoon, ample, unconfirmed, nearReserve, creditsOnly

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public struct Ranked: Equatable, Sendable {
        public let account: RegistryAccount
        public let standing: Standing
        public let headroom: Double?
        public let expires: Date?

        /// The confirmed rest in percent, for the start receipt; nil while unconfirmed.
        public var remaining: Double? {
            headroom.map { $0 + account.reservePercent }
        }
    }

    /// The usable accounts for `model`, best first. `preferred` (the lead's or orchestrator's
    /// account) only breaks ties.
    public static func rank(
        _ accounts: [RegistryAccount], model: String, preferred: Set<AccountID> = [], allowAPI: Bool = false,
        now: Date,
    ) -> [Ranked] {
        accounts.filter {
            (allowAPI || !$0.isAPI) && ModelAvailability.isAvailable($0, model: model, now: now)
                && !ModelAvailability.isAtSwitchThreshold($0, model: model, now: now)
        }
        .map { ranked($0, model: model, now: now) }
        .sorted { lhs, rhs in ordered(lhs, rhs, preferred: preferred) }
    }

    static func ranked(_ account: RegistryAccount, model: String, now: Date) -> Ranked {
        let headroom = ModelAvailability.headroom(account, model: model, now: now)
        let expires = ModelAvailability.expiring(account, model: model, now: now, horizon: horizon)
        let standing: Standing = switch headroom {
        case nil: .unconfirmed
        case let .some(value) where value <= 0: .creditsOnly
        case let .some(value) where value < sparingMargin: .nearReserve
        default: expires == nil ? .ample : .expiringSoon
        }
        return .init(account: account, standing: standing, headroom: headroom, expires: expires)
    }

    private static func ordered(_ lhs: Ranked, _ rhs: Ranked, preferred: Set<AccountID>) -> Bool {
        if lhs.standing != rhs.standing {
            return lhs.standing < rhs.standing
        }
        if lhs.standing == .expiringSoon, let left = lhs.expires, let right = rhs.expires, left != right {
            return left < right
        }
        if let left = lhs.headroom, let right = rhs.headroom, left != right {
            return left > right
        }
        let (left, right) = (preferred.contains(lhs.account.id), preferred.contains(rhs.account.id))
        if left != right {
            return left
        }
        return lhs.account.alias < rhs.account.alias
    }
}
