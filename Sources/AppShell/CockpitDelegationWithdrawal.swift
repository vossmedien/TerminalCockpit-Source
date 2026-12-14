import BoardFeature
import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    /// Runs in the state reconciliation over the receipts it read. A delegation is handled once per run
    /// (`CockpitWorkerPlacements.isRetired`); repeating it is harmless, since every step is idempotent.
    func releaseWithdrawnDelegations(_ receipts: [ExternalDelegationReceipt], in inbox: DelegationInbox) async {
        // Withdrawals of the last day: older ones were freed by an earlier run, and the pass stays bounded.
        let open = receipts.filter {
            $0.state == .declined && $0.withdrawnAt.map { Date().timeIntervalSince($0) < 86400 } == true
        }.map(\.id).filter { !CockpitWorkerPlacements.isRetired($0) }
        guard !open.isEmpty else { return }
        let bindings = CockpitBoardLeadBindings.shared
        await bindings.load()
        for id in open {
            CockpitWorkerPlacements.retire(id)
            bindings.update { $0.release(id) }
            // The receipt is no longer plannable: this clears waiting state, a pending approval and the planning file.
            _ = delegationStillNeedsPlanning(id, in: inbox)
            _ = await orchestration?.cancelDelegationIntake(delegationID: id, reason: "Vom Lead zurückgezogen.")
            // IDs only: the reason may name a repository.
            CockpitOrchestrationLog.logger.notice("delegation \(id, privacy: .public) withdrawn by its owner")
        }
    }
}
