import CoreDomain
import Foundation
import PersistenceAPI

extension OrchestrationController {
    func fail(_ error: Error, source: String = #function) {
        let errorType = String(reflecting: type(of: error))
        OrchestrationLog.logger.error(
            "coordinator failure pause: source \(source, privacy: .public) type \(errorType, privacy: .public)",
        )
        // Persistence errors carry only sizes and revisions; the type alone hid a full document.
        if let persistence = error as? OrchestrationPersistenceError {
            OrchestrationLog.logger.error(
                "persistence: \(persistence.localizedDescription, privacy: .public)",
            )
        }
        notice = error.localizedDescription
        generation += 1
        controlGeneration += 1
        evaluationTask?.cancel()
        evaluationTask = nil
        evaluationID = nil
        isPaused = true
        stopEvents()
    }
}

public extension OrchestrationController {
    /// Supervised sessions whose native goal stopped at its account's usage limit.
    var usageLimitedSessionIDs: [SessionID] {
        nativeGoalStatuses.filter { $0.value == "usageLimited" }.map(\.key)
    }

    /// Supervised sessions whose goal the quota reserve paused and that are still paused: they
    /// continue on another account instead of waiting for their own quota to return.
    var quotaPausedSessionIDs: [SessionID] {
        let statuses = nativeGoalStatuses
        let paused = state.journal.filter {
            $0.actionKind == .quotaPause && $0.deliveryState == .effective
                && $0.outcome?.hasPrefix(Self.quotaResumeMarker) != true
        }
        return Array(Set(paused.map(\.target.sessionID).filter { statuses[$0] == "paused" }))
    }

    /// Fresh included quota above the minimum, or explicitly permitted existing credits, qualify.
    /// Accounts without a readable usage source, such as API-key providers, never qualify.
    func failoverAccount(among candidates: [AccountID], minimumPercent: Double = 10) async -> AccountID? {
        guard let quotaReader, minimumPercent.isFinite, (0 ... 100).contains(minimumPercent) else { return nil }
        var best: (id: AccountID, snapshot: OrchestrationQuotaSnapshot, configured: OrchestrationAccountReserve?)?
        for accountID in candidates {
            let configured = state.settings.accountReserves?.first { $0.accountID == accountID }
            let reserve = configured ?? .init(accountID: accountID, remainingPercent: 0)
            guard case let .available(snapshot) = await quotaReader.quotaStatus(accountID: accountID, force: true),
                  state.settings.accountReserves?.first(where: { $0.accountID == accountID }) == configured,
                  snapshot.permits(reserve),
                  snapshot.remainingPercent > minimumPercent || snapshot.permitsCredits(reserve)
            else { continue }
            if snapshot.remainingPercent > best?.snapshot.remainingPercent ?? -1 {
                best = (accountID, snapshot, configured)
            }
        }
        guard let best,
              state.settings.accountReserves?.first(where: { $0.accountID == best.id }) == best.configured
        else { return nil }
        let reserve = best.configured ?? .init(accountID: best.id, remainingPercent: 0)
        guard best.snapshot.permits(reserve),
              best.snapshot.remainingPercent > minimumPercent || best.snapshot.permitsCredits(reserve)
        else { return nil }
        return best.id
    }
}
