import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Tiles that no longer exist leave supervision: a finished task or one without an order is
    /// archived and compacts with the finished history, so ended workers cannot grow the persisted
    /// document without bound. Unfinished user work stays listed after its tile is gone: on
    /// 17.10.2026 archiving every task of an absent tile dropped blocked and paused native goals.
    /// Connected sessions, the coordinator and work-package parents are never released here.
    func releaseAbsentSessions(present: Set<SessionID>) async {
        await bootstrap()
        guard didLoad, !present.isEmpty else { return }
        // Bound before any mutation: the filter must not read `state` while `removeAll` writes it.
        let coordinatorThread = state.settings.orchestratorThreadID, connected = Set(contexts.keys)
        let absent = { (identity: OrchestrationSessionIdentity) in
            !present.contains(identity.sessionID) && !connected.contains(identity)
                && identity.threadID != coordinatorThread
        }
        let parents = Set(state.workPackages.map(\.parentTaskID))
        var changed = false
        for index in state.tasks.indices where !state.tasks[index].isArchived {
            let task = state.tasks[index]
            guard let owner = task.responsibleSession, absent(owner), !parents.contains(task.id),
                  task.isReleasableWithoutSession else { continue }
            state.tasks[index].archivedAt = Date()
            state.tasks[index].snapshot.isFresh = false
            archiveDecisions(for: task.id)
            snapshots[task.id] = nil
            pending.removeAll { $0 == task.id }
            dependencyRefreshes.remove(task.id)
            changed = true
        }
        let owners = Set(state.tasks.filter { !$0.isArchived }.compactMap(\.responsibleSession))
        let before = state.settings.selectedSessions.count
        state.settings.selectedSessions.removeAll { absent($0) && !owners.contains($0) }
        changed = changed || state.settings.selectedSessions.count != before
        guard changed else { return }
        generation += 1
        invalidatePendingDecisions()
        do { try await persist() } catch { fail(error) }
    }
}

extension OrchestrationTask {
    /// Completed, or a bare session assignment that never carried an order.
    var isReleasableWithoutSession: Bool {
        snapshot.status == .completed || hasNoOrder
    }
}
