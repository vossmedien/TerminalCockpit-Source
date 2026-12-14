import CoreDomain
import Foundation
import OrchestrationFeature
import UsageFeature

extension LiveAccountRuntimeManager: OrchestrationQuotaReading {
    public func quotaStatus(accountID: AccountID, force: Bool) async -> OrchestrationQuotaStatus {
        let state = await usageState(for: accountID, policy: force ? .force : .ifStale)
        return Self.quotaStatus(from: state, accountID: accountID)
    }

    nonisolated static func quotaStatus(
        from state: AccountUsageState, accountID: AccountID, at date: Date = Date(),
    ) -> OrchestrationQuotaStatus {
        guard case let .fresh(snapshot) = state, snapshot.account.id == accountID,
              snapshot.fetchedAt <= date, snapshot.isFresh(at: date),
              [snapshot.primary, snapshot.secondary].compactMap(\.self).allSatisfy({
                  $0.remainingPercent.isFinite && (0 ... 100).contains($0.remainingPercent)
              }),
              // The binding window by the shared rule the sidebar shows (UsageQuota).
              let window = snapshot.quotaWindows(at: date).first else {
            return .unavailable(String(
                localized: "Kein frisches Codex-Prozentkontingent verfügbar. Automatische Arbeit bleibt gesperrt.",
                bundle: .main,
            ))
        }
        return .available(.init(
            remainingPercent: window.remainingPercent, resetsAt: window.resetsAt,
            fetchedAt: snapshot.fetchedAt, staleAt: snapshot.staleAt,
            codexCredits: snapshot.codexCredits, spendControlReached: snapshot.spendControlReached,
        ))
    }

    public func waitForQuotaEvent(accountID: AccountID, timeout: Duration) async -> Bool {
        await waitForUsageEvent(for: accountID, timeout: timeout)
    }
}
