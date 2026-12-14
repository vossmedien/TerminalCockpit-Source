import Foundation

public struct AccountDescriptor: Codable, Equatable, Sendable {
    public let type: String
    public let email: String?
    public let planType: String?
}

public struct AccountReadParams: Codable, Equatable, Sendable {
    public let refreshToken: Bool

    public init(refreshToken: Bool = false) {
        self.refreshToken = refreshToken
    }
}

public struct AccountReadResult: Codable, Equatable, Sendable {
    public let account: AccountDescriptor?
    public let requiresOpenaiAuth: Bool
    public let workspaceRouting: AccountWorkspaceRouting?

    public init(
        account: AccountDescriptor?, requiresOpenaiAuth: Bool, workspaceRouting: AccountWorkspaceRouting? = nil,
    ) {
        self.account = account
        self.requiresOpenaiAuth = requiresOpenaiAuth
        self.workspaceRouting = workspaceRouting
    }
}

/// Native 0.160 routing metadata; the origin is metadata, not permission to contact it.
public struct AccountWorkspaceRouting: Codable, Equatable, Sendable {
    public let accountRoutingOverride: AccountRoutingOverride
    public let backendOrigin: String
    public let chatgptAccountId: String

    public init(accountRoutingOverride: AccountRoutingOverride, backendOrigin: String, chatgptAccountId: String) {
        self.accountRoutingOverride = accountRoutingOverride
        self.backendOrigin = backendOrigin
        self.chatgptAccountId = chatgptAccountId
    }
}

public enum AccountRoutingOverride: String, Codable, Equatable, Sendable {
    case noConstraint = "NO_CONSTRAINT"
    case us
    case usCr = "us_cr"
}

public struct DeviceCodeLoginParams: Codable, Equatable, Sendable {
    public let type: String

    public init() {
        type = "chatgptDeviceCode"
    }
}

public struct DeviceCodeLoginResult: Codable, Equatable, Sendable {
    public let type: String
    public let loginId: String
    public let verificationUrl: String
    public let userCode: String
}

public struct BrowserLoginParams: Codable, Equatable, Sendable {
    public let type: String
    public let codexStreamlinedLogin: Bool
    public let useHostedLoginSuccessPage: Bool

    public init() {
        type = "chatgpt"
        codexStreamlinedLogin = true
        useHostedLoginSuccessPage = true
    }
}

public struct BrowserLoginResult: Codable, Equatable, Sendable {
    public let type: String
    public let loginId: String
    public let authUrl: String
}

public struct CancelAccountLoginParams: Codable, Equatable, Sendable {
    public let loginId: String

    public init(loginId: String) {
        self.loginId = loginId
    }
}

public struct CancelAccountLoginResult: Codable, Equatable, Sendable {
    public let status: String
}

public struct AccountLoginCompletedNotification: Codable, Equatable, Sendable {
    public let loginId: String?
    public let success: Bool
    public let error: String?
}

public struct RateLimitWindow: Codable, Equatable, Sendable {
    public let usedPercent: Double
    public let windowDurationMins: Int?
    public let resetsAt: Int?
}

public struct CreditsSnapshot: Codable, Equatable, Sendable {
    public let hasCredits: Bool
    public let unlimited: Bool
    public let balance: String?

    public init(hasCredits: Bool, unlimited: Bool, balance: String?) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance
    }
}

public struct RateLimitSnapshot: Codable, Equatable, Sendable {
    public let limitId: String?
    public let limitName: String?
    public let primary: RateLimitWindow?
    public let secondary: RateLimitWindow?
    public let planType: String?
    public let rateLimitReachedType: String?
    public let credits: CreditsSnapshot?
    public let spendControlReached: Bool?

    public init(
        limitId: String?,
        limitName: String?,
        primary: RateLimitWindow?,
        secondary: RateLimitWindow?,
        planType: String?,
        rateLimitReachedType: String?,
        credits: CreditsSnapshot? = nil,
        spendControlReached: Bool? = nil,
    ) {
        self.limitId = limitId
        self.limitName = limitName
        self.primary = primary
        self.secondary = secondary
        self.planType = planType
        self.rateLimitReachedType = rateLimitReachedType
        self.credits = credits
        self.spendControlReached = spendControlReached
    }
}

public struct AccountRateLimitsResult: Codable, Equatable, Sendable {
    public let rateLimits: RateLimitSnapshot
    public let rateLimitsByLimitId: [String: RateLimitSnapshot]?
    public let accountId: String?
    public let ordinaryUsageAllowed: Bool?

    public init(
        rateLimits: RateLimitSnapshot,
        rateLimitsByLimitId: [String: RateLimitSnapshot]?,
        accountId: String? = nil,
        ordinaryUsageAllowed: Bool? = nil,
    ) {
        self.rateLimits = rateLimits
        self.rateLimitsByLimitId = rateLimitsByLimitId
        self.accountId = accountId
        self.ordinaryUsageAllowed = ordinaryUsageAllowed
    }
}

public struct AccountRateLimitsUpdatedNotification: Codable, Equatable, Sendable {
    public let rateLimits: RateLimitSnapshot

    public init(rateLimits: RateLimitSnapshot) {
        self.rateLimits = rateLimits
    }
}

public enum UsageFreshness: String, Codable, Equatable, Sendable {
    case fresh
    case stale
}

public struct TimestampedRateLimits: Codable, Equatable, Sendable {
    public let value: AccountRateLimitsResult
    public let source: String
    public let fetchedAt: Date
    public let staleAt: Date

    public init(
        value: AccountRateLimitsResult,
        source: String,
        fetchedAt: Date = Date(),
        maxAge: TimeInterval = 300,
    ) {
        self.value = value
        self.source = source
        self.fetchedAt = fetchedAt
        staleAt = fetchedAt.addingTimeInterval(maxAge)
    }

    public func freshness(at date: Date = Date()) -> UsageFreshness {
        date < staleAt ? .fresh : .stale
    }
}

public struct AccountTokenUsageSummary: Codable, Equatable, Sendable {
    public let lifetimeTokens: Int64?
    public let peakDailyTokens: Int64?
    public let longestRunningTurnSec: Int64?
    public let currentStreakDays: Int64?
    public let longestStreakDays: Int64?
}

public struct AccountTokenUsageDailyBucket: Codable, Equatable, Sendable {
    public let startDate: String
    public let tokens: Int64
}

public struct AccountTokenUsageResult: Codable, Equatable, Sendable {
    public let summary: AccountTokenUsageSummary
    public let dailyUsageBuckets: [AccountTokenUsageDailyBucket]?
}

public struct TimestampedTokenUsage: Codable, Equatable, Sendable {
    public let value: AccountTokenUsageResult
    public let source: String
    public let fetchedAt: Date
    public let staleAt: Date

    public init(
        value: AccountTokenUsageResult,
        source: String,
        fetchedAt: Date = Date(),
        maxAge: TimeInterval = 900,
    ) {
        self.value = value
        self.source = source
        self.fetchedAt = fetchedAt
        staleAt = fetchedAt.addingTimeInterval(maxAge)
    }

    public func freshness(at date: Date = Date()) -> UsageFreshness {
        date < staleAt ? .fresh : .stale
    }
}
