import Foundation

public extension OrchestrationState {
    /// `present`: sessions with a visible tile, a running process, or a restore or reopen in flight.
    func closedTileHistory(present: Set<SessionID>) -> [OrchestrationTask] {
        var referenced = Set(workPackages.map(\.parentTaskID))
        referenced.formUnion(journal.filter { !$0.isResolvedForRetention }.map(\.taskID))
        for task in tasks where !task.isArchived {
            referenced.formUnion(task.snapshot.dependencies)
        }
        let coordinatorThread = settings.orchestratorThreadID
        return tasks.filter { task in
            guard task.workflow == nil, task.handover == nil, !referenced.contains(task.id),
                  let owner = task.owningSession,
                  !present.contains(owner.sessionID),
                  owner.threadID == nil || owner.threadID != coordinatorThread else { return false }
            return task.isArchived || task.snapshot.status == .completed || task.isBareAssignment
        }
    }
}

public extension OrchestrationTask {
    /// A session assignment that never carried an order (no goal text, criteria or document) and is
    /// neither working nor waiting for a decision.
    var isBareAssignment: Bool {
        workflow == nil && source.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && snapshot.completionCriteria.isEmpty && [.unknown, .waiting, .completed].contains(snapshot.status)
    }
}
