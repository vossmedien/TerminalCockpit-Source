import Foundation

/// Refreshes the open set after the native notification read, so a slow sweep cannot
/// withdraw a session's newly posted replacement from an earlier snapshot.
@MainActor
final class CockpitQuestionNotificationSweep {
    private var firstUpdate: Date?
    private var lastSweep: Date?
    private var closedSince: [String: Date] = [:]
    private(set) var task: Task<Void, Never>?

    func update(
        open: Set<String>, now: Date, center: any CockpitQuestionBannerCenter,
        ledger: CockpitNotificationLedger, currentOpen: @escaping @MainActor () -> Set<String>,
    ) {
        firstUpdate = firstUpdate ?? now
        guard let firstUpdate, CockpitStaleQuestionNotifications.sweepIsDue(
            now: now, since: firstUpdate, lastSweep: lastSweep, pending: !closedSince.isEmpty,
        ) else { return }
        if lastSweep == nil {
            ledger.forgetAnnounced(except: open)
        }
        lastSweep = now
        task = Task { [weak self] in
            let delivered = await center.delivered()
            guard let self else { return }
            let stale = CockpitStaleQuestionNotifications.stale(
                delivered, open: currentOpen(), now: now, closedSince: &closedSince,
            )
            guard !stale.isEmpty else { return }
            center.withdraw(stale)
            CockpitOrchestrationLog.logger.notice("withdrew \(stale.count) question notifications of closed questions")
        }
    }
}
