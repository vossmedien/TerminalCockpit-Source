import CoreDomain
import Foundation

public struct OrchestrationQuotaSnapshot: Equatable, Sendable {
    public let remainingPercent: Double
    public let resetsAt: Date?
    public let fetchedAt: Date
    public let staleAt: Date
    public let codexCredits: CodexUsageCredits?
    public let spendControlReached: Bool?

    public init(
        remainingPercent: Double, resetsAt: Date?, fetchedAt: Date, staleAt: Date,
        codexCredits: CodexUsageCredits? = nil, spendControlReached: Bool? = nil,
    ) {
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.fetchedAt = fetchedAt
        self.staleAt = staleAt
        self.codexCredits = codexCredits
        self.spendControlReached = spendControlReached
    }

    public func permits(_ reserve: OrchestrationAccountReserve, at date: Date = Date()) -> Bool {
        guard isValidAndFresh(reserve, at: date) else { return false }
        return remainingPercent > Double(reserve.remainingPercent) || permitsCredits(reserve, at: date)
    }

    /// Only explicitly opted-in accounts may spend their already owned native usage credits.
    public func permitsCredits(_ reserve: OrchestrationAccountReserve, at date: Date = Date()) -> Bool {
        isValidAndFresh(reserve, at: date) && reserve.allowsExistingCredits == true
            && spendControlReached != true && codexCredits?.permitsWork == true
    }

    /// Unknown availability holds back new work but does not justify interrupting a running goal.
    public func requiresWorkProtection(_ reserve: OrchestrationAccountReserve, at date: Date = Date()) -> Bool {
        guard isValidAndFresh(reserve, at: date), remainingPercent <= Double(reserve.remainingPercent),
              !permitsCredits(reserve, at: date) else { return false }
        return reserve.allowsExistingCredits != true || codexCredits != nil || spendControlReached == true
    }

    private func isValidAndFresh(_ reserve: OrchestrationAccountReserve, at date: Date) -> Bool {
        remainingPercent.isFinite && (0 ... 100).contains(remainingPercent)
            && (0 ... 100).contains(reserve.remainingPercent) && fetchedAt <= date && date < staleAt
    }
}

public enum OrchestrationQuotaStatus: Equatable, Sendable {
    case available(OrchestrationQuotaSnapshot)
    case unavailable(String)

    public func permits(_ reserve: OrchestrationAccountReserve) -> Bool {
        guard case let .available(snapshot) = self else { return false }
        return snapshot.permits(reserve)
    }
}

public protocol OrchestrationQuotaReading: Sendable {
    func quotaStatus(accountID: AccountID, force: Bool) async -> OrchestrationQuotaStatus
    func waitForQuotaEvent(accountID: AccountID, timeout: Duration) async -> Bool
}
