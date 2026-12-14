import BoardFeature
import CockpitInboxFeature
import Foundation

/// #348: `cockpit_delegate_cancel` ends a not yet started delegation in its receipt (`declined`, `withdrawnAt`,
/// written by the helper under the report writer lock). The receipt alone keeps it from starting: planning and
/// launch read `received` / `approved` only (`CockpitDelegationDeferrals.mayPlan`, `mayLaunch`). What the helper
/// cannot reach is the app's own memory: this pass frees the delegation's placement claim and its ticket
/// reservation, drops a waiting or pending-approval entry and cancels a planned work package. The ticket on
/// the board goes back to "Bereit" by the board housekeeping, which reads a `declined` worker as gone.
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
