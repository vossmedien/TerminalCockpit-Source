import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// Delegations an earlier run took but did not decide. Read once per app run, before the first
/// request of this run is taken, so nothing this run is planning can be mistaken for interrupted.
@MainActor
enum CockpitDelegationRecovery {
    static var checked = false
    static var found = DelegationInbox.InterruptedPlannings()
    static var orphans: [ExternalDelegationReceipt] = []
    static var foundAt: Date?
    /// IDs handed back for planning; each spends its one retry when its plan starts.
    static var replanning = Set<String>()
    /// A receipt younger than this may belong to a request the helper is still writing.
    static let orphanAge: TimeInterval = 120
    /// Right after a restart the coordinator is briefly paused; past this the plan runs regardless
    /// and declines with its own reason if the coordinator is still unavailable.
    static let readinessWait: TimeInterval = 10 * 60

    /// A session's request needs its requester's tile back; an external agent's has no session.
    static func isReady(_ request: DelegationRequest, sessionsLoaded: Bool) -> Bool {
        sessionsLoaded || request.externalAgentID != nil
    }

    /// Planned before the restart after all: a saved pending approval or a started worker.
    static func wasPlanned(_ id: String, in links: CockpitWorkerLinks) -> Bool {
        links.approvals.contains { $0.id == id } || links.worker(for: id) != nil
    }
}

extension CockpitRootView {
    /// The requests to plan again, exactly once; the rest are declined with their reason. Each
    /// waits for what it needs: the coordinator, and for a session's request the sessions too, so
    /// a replan is not refused as "not connected" and an external one does not wait for tiles.
    func recoverInterruptedDelegations(in inbox: DelegationInbox) async -> [DelegationRequest] {
        await discoverInterruptedDelegations(in: inbox)
        // The readiness wait counts from the first cycle after the launch hold, not from the read.
        if CockpitDelegationRecovery.foundAt == nil {
            CockpitDelegationRecovery.foundAt = Date()
        }
        let waitedOut = Date().timeIntervalSince(CockpitDelegationRecovery.foundAt ?? Date())
            > CockpitDelegationRecovery.readinessWait
        let coordinatorReady = waitedOut
            || orchestration.map { $0.state.settings.enabled && !$0.isPaused } == true
        let sessionsReady = waitedOut || !workspaceSessions.isEmpty
        let isReady = { (request: DelegationRequest) in
            (coordinatorReady || isProjectLeadRequest(request))
                && CockpitDelegationRecovery.isReady(request, sessionsLoaded: sessionsReady)
        }
        let found = CockpitDelegationRecovery.found
        CockpitDelegationRecovery.found = .init(
            replan: found.replan.filter { !isReady($0) }, abandoned: found.abandoned.filter { !isReady($0) },
        )
        let orphans = coordinatorReady ? CockpitDelegationRecovery.orphans : []
        if coordinatorReady {
            CockpitDelegationRecovery.orphans = []
        }
        return await settleRecoveredDelegations(
            .init(replan: found.replan.filter(isReady), abandoned: found.abandoned.filter(isReady)),
            orphans: orphans, in: inbox,
        )
    }

    /// The one read per run, before this run takes its first request; the launch hold's click path
    /// calls it too, so a request planned under the hold is never mistaken for an interrupted one.
    func discoverInterruptedDelegations(in inbox: DelegationInbox) async {
        guard !CockpitDelegationRecovery.checked else { return }
        CockpitDelegationRecovery.checked = true
        let cutoff = Date().addingTimeInterval(-CockpitDelegationRecovery.orphanAge)
        let found = await Task.detached(priority: .utility) {
            inbox.settleLegacyForwards()
            return (inbox.interruptedPlannings(), inbox.orphanedReceipts(before: cutoff))
        }.value
        (CockpitDelegationRecovery.found, CockpitDelegationRecovery.orphans) = found
    }

    /// Under the launch hold: a clicked request an earlier run took but did not decide is planned
    /// again once (its retry is spent as usual); every other interrupted request waits for the hold.
    func takeInterruptedClickedDelegations(_ ids: Set<String>) -> [DelegationRequest] {
        let clicked = CockpitDelegationRecovery.found.replan.filter { ids.contains($0.id) && !wasPlanned($0.id) }
        guard !clicked.isEmpty else { return [] }
        let taken = Set(clicked.map(\.id))
        CockpitDelegationRecovery.found.replan.removeAll { taken.contains($0.id) }
        CockpitDelegationRecovery.replanning.formUnion(taken)
        return clicked
    }

    private func wasPlanned(_ id: String) -> Bool {
        CockpitDelegationRecovery.wasPlanned(id, in: .shared)
    }

    private func settleRecoveredDelegations(
        _ interrupted: DelegationInbox.InterruptedPlannings, orphans: [ExternalDelegationReceipt],
        in inbox: DelegationInbox,
    ) async -> [DelegationRequest] {
        var replan: [DelegationRequest] = []
        for request in interrupted.replan + interrupted.abandoned where wasPlanned(request.id) {
            await Task.detached(priority: .utility) { inbox.finishPlanning(request.id) }.value
        }
        for request in interrupted.replan where !wasPlanned(request.id) {
            CockpitOrchestrationLog.logger
                .notice("delegation \(request.id, privacy: .public) planned again after restart")
            CockpitDelegationRecovery.replanning.insert(request.id)
            replan.append(request)
        }
        for request in interrupted.abandoned where !wasPlanned(request.id) {
            await declineInterruptedDelegation(
                request.id, requester: requester(of: request)?.id, in: inbox,
                reason: String(
                    localized: """
                    Die Planung wurde erneut durch einen Neustart des Cockpits unterbrochen; nichts gestartet. \
                    Reiche den Auftrag bei Bedarf neu mit cockpit_delegate ein.
                    """,
                    bundle: .main,
                ),
            )
        }
        for receipt in orphans where !wasPlanned(receipt.id) {
            await declineInterruptedDelegation(
                receipt.id, requester: nil, in: inbox,
                reason: String(
                    localized: """
                    Die Delegation ging bei einem Neustart des Cockpits verloren, bevor sie eingeplant war; \
                    nichts gestartet. Reiche den Auftrag bei Bedarf neu mit cockpit_delegate ein.
                    """,
                    bundle: .main,
                ),
            )
        }
        return replan
    }

    /// Right before a recovered request is planned again: its one retry is spent now, not on discovery.
    func beginRecoveredPlanning(_ request: DelegationRequest, in inbox: DelegationInbox) async {
        guard CockpitDelegationRecovery.replanning.remove(request.id) != nil else { return }
        await Task.detached(priority: .utility) { inbox.beginReplanning(request.id) }.value
    }

    /// The requester hears it when it is known; otherwise the coordinator's chat names it. The
    /// request's files stay until the decline is saved, so a failed save is found again next launch.
    private func declineInterruptedDelegation(
        _ id: String, requester: SessionID?, in inbox: DelegationInbox, reason: String,
    ) async {
        CockpitOrchestrationLog.logger.notice(
            "delegation \(id, privacy: .public) not started after restart: \(reason, privacy: .public)",
        )
        let outcome = await Task.detached(priority: .utility) {
            inbox.declineInterrupted(id: id, reason: reason)
        }.value
        guard outcome.settled, outcome.declined || requester != nil else { return }
        CockpitDelegationFailures.reasons[id] = reason
        if let requester {
            CockpitWorkerLinks.shared.queue(
                String(localized: "[Cockpit] Die Delegation \(id) startet nicht: \(reason)", bundle: .main),
                for: requester, sender: .cockpit,
            )
            raiseDelegationFailureNotice(id, requester: requester, reason: reason)
        } else {
            await orchestration?.noteInChat(
                String(localized: "Delegation \(id) nicht gestartet. \(reason)", bundle: .main),
            )
        }
    }
}
