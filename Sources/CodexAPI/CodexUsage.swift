import CoreDomain
import Foundation

public struct CodexUsageWindow: Equatable, Sendable {
    public let usedPercent: Double
    public let windowDurationMinutes: Int?
    public let resetsAt: Date?

    public init(usedPercent: Double, windowDurationMinutes: Int?, resetsAt: Date?) {
        self.usedPercent = usedPercent
        self.windowDurationMinutes = windowDurationMinutes
        self.resetsAt = resetsAt
    }
}

public struct CodexLabeledUsageWindow: Equatable, Sendable {
    public let label: String
    public let window: CodexUsageWindow
    public let countsAsPlanLimit: Bool

    public init(label: String, window: CodexUsageWindow, countsAsPlanLimit: Bool = false) {
        self.label = label
        self.window = window
        self.countsAsPlanLimit = countsAsPlanLimit
    }
}

public struct CodexUsageSnapshot: Equatable, Sendable {
    public let limitName: String?
    public let plan: String?
    public let primary: CodexUsageWindow?
    public let secondary: CodexUsageWindow?
    public let source: String
    public let fetchedAt: Date
    public let staleAt: Date
    public let creditBalance: AccountCreditBalance?
    public let codexCredits: CodexUsageCredits?
    public let spendControlReached: Bool?
    public let ordinaryUsageAllowed: Bool?
    public let providerAccountID: String?
    public let rateLimitReachedType: String?
    /// Further provider windows beside the plan's two. `countsAsPlanLimit` marks a real
    /// plan limit (OpenCode's month); other extras stay display-only.
    public let extraWindows: [CodexLabeledUsageWindow]

    public init(
        limitName: String?,
        plan: String?,
        primary: CodexUsageWindow?,
        secondary: CodexUsageWindow?,
        source: String,
        fetchedAt: Date,
        staleAt: Date,
        creditBalance: AccountCreditBalance? = nil,
        codexCredits: CodexUsageCredits? = nil,
        spendControlReached: Bool? = nil,
        ordinaryUsageAllowed: Bool? = nil,
        providerAccountID: String? = nil,
        rateLimitReachedType: String? = nil,
        extraWindows: [CodexLabeledUsageWindow] = [],
    ) {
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
}

public protocol CodexUsageReading: Sendable {
    func readUsage() async throws -> CodexUsageSnapshot
    func waitForUsageUpdate(timeout: Duration) async -> Bool
}

public enum CodexUsageReadError: Error, Sendable {
    case authenticationRequired(message: String)
}
