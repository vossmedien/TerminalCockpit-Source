import CoreDomain
import Foundation

public struct UsageAccount: Identifiable, Equatable, Sendable {
    public let id: AccountID
    public let alias: String

    public init(id: AccountID, alias: String) {
        self.id = id
        self.alias = alias
    }
}

public struct UsageWindow: Equatable, Sendable {
    public let usedPercent: Double
    public let remainingPercent: Double
    public let durationMinutes: Int?
    public let resetsAt: Date?

    public init(usedPercent: Double, durationMinutes: Int?, resetsAt: Date?) {
        let finite = usedPercent.isFinite ? usedPercent : 0
        self.usedPercent = min(max(finite, 0), 100)
        remainingPercent = 100 - self.usedPercent
        self.durationMinutes = durationMinutes
        self.resetsAt = resetsAt
    }

    /// Once its reset has passed, the reported share no longer says anything about now: the window
    /// is unknown until the provider reports again, never "still used up" and never "full".
    public func applies(at now: Date) -> Bool {
        resetsAt.map { $0 > now } ?? true
    }
}

/// The one rule for "how much is left": every window is a separate limit, and the binding one is
/// the smallest remaining share among those still applying. Windows are never added or averaged.
/// Display, reserves, failover thresholds and allocation all read this, so they show one number.
public enum UsageQuota {
    /// The applying windows, tightest first (ties: the shorter window first).
    public static func applying(_ windows: [UsageWindow?], at now: Date) -> [UsageWindow] {
        windows.compactMap(\.self).filter { $0.applies(at: now) && $0.remainingPercent.isFinite }
            .sorted { lhs, rhs in
                lhs.remainingPercent != rhs.remainingPercent
                    ? lhs.remainingPercent < rhs.remainingPercent
                    : (lhs.durationMinutes ?? .max) < (rhs.durationMinutes ?? .max)
            }
    }

    public static func binding(_ windows: [UsageWindow?], at now: Date) -> UsageWindow? {
        applying(windows, at: now).first
    }

    public static func remaining(_ windows: [UsageWindow?], at now: Date) -> Double? {
        binding(windows, at: now)?.remainingPercent
    }

    /// The whole percent shown and compared everywhere: rounded down, so 9.6 % never reads as 10 %
    /// above a 10 % switch threshold.
    public static func wholePercent(_ remaining: Double) -> Int {
        Int(max(0, min(100, remaining)).rounded(.down))
    }
}

/// A further quota window a provider reports. A plan-level extra (OpenCode's month) counts like
/// the primary windows; a model's own week stays display-only.
public struct LabeledUsageWindow: Equatable, Sendable {
    public let label: String
    public let window: UsageWindow
    /// A plan limit (OpenCode's monthly meter) binds like primary/secondary; a model's
    /// own week stays a display note and never reaches reserves or the limit warning.
    public let countsAsPlanLimit: Bool

    public init(label: String, window: UsageWindow, countsAsPlanLimit: Bool = false) {
        self.label = label
        self.window = window
        self.countsAsPlanLimit = countsAsPlanLimit
    }
}

public struct AccountUsageSnapshot: Equatable, Sendable {
    public let account: UsageAccount
    public let limitName: String?
    public let plan: String?
    public let primary: UsageWindow?
    public let secondary: UsageWindow?
    public let source: String
    public let fetchedAt: Date
    public let staleAt: Date
    public let creditBalance: AccountCreditBalance?
    public let codexCredits: CodexUsageCredits?
    public let spendControlReached: Bool?
    public let ordinaryUsageAllowed: Bool?
    public let providerAccountID: String?
    public let rateLimitReachedType: String?
    /// Display only: `primary` and `secondary` alone drive reserves and `hasReachedLimit`.
    public let extraWindows: [LabeledUsageWindow]

    public init(
        account: UsageAccount,
        limitName: String?,
        plan: String?,
        primary: UsageWindow?,
        secondary: UsageWindow?,
        source: String,
        fetchedAt: Date,
        staleAt: Date,
        creditBalance: AccountCreditBalance? = nil,
        codexCredits: CodexUsageCredits? = nil,
        spendControlReached: Bool? = nil,
        ordinaryUsageAllowed: Bool? = nil,
        providerAccountID: String? = nil,
        rateLimitReachedType: String? = nil,
        extraWindows: [LabeledUsageWindow] = [],
    ) {
        self.account = account
        self.limitName = limitName
        self.plan = plan
        self.primary = primary
        self.secondary = secondary
        self.source = source
        self.fetchedAt = fetchedAt
        self.staleAt = staleAt
        self.creditBalance = creditBalance
        self.codexCredits = codexCredits
        self.spendControlReached = spendControlReached
        self.ordinaryUsageAllowed = ordinaryUsageAllowed
        self.providerAccountID = providerAccountID
        self.rateLimitReachedType = rateLimitReachedType
        self.extraWindows = extraWindows
    }

    public func isFresh(at date: Date = Date()) -> Bool {
        date < staleAt
    }

    /// The plan's applying windows (`primary`, `secondary`), tightest first; model weeks stay aside.
    public func quotaWindows(at now: Date) -> [UsageWindow] {
        UsageQuota.applying(
            [primary, secondary] + extraWindows.filter(\.countsAsPlanLimit).map(\.window),
            at: now,
        )
    }

    /// What the account may still use, 0…100: its binding window; nil when no window applies.
    public func remainingPercent(at now: Date) -> Double? {
        quotaWindows(at: now).first?.remainingPercent
    }

    public var hasReachedLimit: Bool {
        ([primary, secondary] + extraWindows.filter(\.countsAsPlanLimit).map(\.window))
            .compactMap(\.self)
            .contains { $0.remainingPercent <= 0 }
    }
}

public enum AccountUsageState: Equatable, Sendable {
    case loading
    case fresh(AccountUsageSnapshot)
    case stale(AccountUsageSnapshot)
    case unavailable(message: String)
    case authRequired(message: String)

    public var snapshot: AccountUsageSnapshot? {
        switch self {
        case let .fresh(snapshot), let .stale(snapshot): snapshot
        case .loading, .unavailable, .authRequired: nil
        }
    }

    public var recoveryNextAction: String? {
        switch self {
        case .authRequired:
            String(
                localized: "Diesen Account erneut anmelden; andere Accounts und Sessions laufen weiter.",
                bundle: .main,
            )
        case .unavailable:
            String(localized: "Netzwerk und Accountverbindung prüfen, dann aktualisieren.", bundle: .main)
        case .loading, .fresh, .stale:
            nil
        }
    }
}

public enum UsageRefreshPolicy: Equatable, Sendable {
    case ifStale
    case force
}
