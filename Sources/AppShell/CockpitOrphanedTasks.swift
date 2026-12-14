import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// A task is not orphaned while its session has a visible tile, a running process, or a
    /// restore or reopen in flight.
    func presentSessionIDs() -> Set<SessionID> {
        let visible = Set(workspaceTiles.visibleSessions(in: workspaceSessions).map(\.id))
        return Set(workspaceSessions.lazy.filter { session in
            visible.contains(session.id) || runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
                || CockpitRestoreInFlight.sessions.contains(session.id)
                || CockpitSessionReopenControl.openingTargets[session.id] != nil
        }.map(\.id))
    }

    /// Closed sessions whose goal is complete or whose worker report was accepted. Automatic
    /// closes (finished worker, completed goal, finished goal-less turn) close only finished work.
    func finishedSessionIDs(excluding present: Set<SessionID>) -> Set<SessionID> {
        Set(allWorkspaceSessions.lazy.filter { session in
            !present.contains(session.id)
                && (CockpitClosedTiles.record(for: session.id)?.automatic == true
                    || CockpitWorkerLinks.shared.links[session.id]?.accepted == true
                    || cachedSessionGoal(session)?.state == .complete
                    || CockpitWorkerRetention.goalReads[session.id]?.goal?.state == .complete)
        }.map(\.id))
    }

    /// Runs with session assignment, so a closed tile's task is settled within one supervision pass;
    /// its finished history then leaves the orchestration document (at most every ten minutes).
    func reconcileOrphanedTasks() async {
        guard isPrimaryWindow, didBootstrapWorkspace, let orchestration else { return }
        let present = presentSessionIDs()
        await orchestration.reconcileOrphanedTasks(present: present, finished: finishedSessionIDs(excluding: present))
        await orchestration.moveClosedTileHistory(present: presentSessionIDs())
    }
}
