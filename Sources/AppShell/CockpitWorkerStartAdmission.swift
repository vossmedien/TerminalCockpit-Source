import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    /// The handoff identity and the saving-mode planning check: before any worktree or process exists.
    /// Called from `startWorker`, so plan-less starts and restarts are checked as well. The planning
    /// stage reserves a one-off approval; the effect check in `launchWorker` consumes it, so an approval
    /// is never burned by a plan whose start never happens (review 5, point 5).
    func admitWorkerStart(
        _ action: OrchestratorAction, id: String?, project: PersistedProject, account: AccountID,
    ) async throws -> String {
        let delegation = try Self.requiredHandoffID(action, delegationID: id)
        try WorkerAdmission.requireUnreservedHandoffID(delegation)
        try await requireSpendingAllowed(
            action, project: project, delegation: delegation, account: account, stage: .planning,
        )
        return delegation
    }
}
