import CoreDomain
import Foundation

extension OrchestrationController {
    func enqueueDependents(of id: OrchestrationTaskID, excluding evaluated: Set<OrchestrationTaskID> = []) {
        for index in state.tasks.indices {
            let task = state.tasks[index]
            guard !task.isArchived, task.snapshot.dependencies.contains(id), !evaluated.contains(task.id),
                  let identity = task.responsibleSession,
                  state.settings.selectedSessions.contains(identity) else { continue }
            state.tasks[index].snapshot.revision += 1
            state.tasks[index].snapshot.isFresh = false
            dependencyRefreshes.insert(task.id)
            for journalIndex in state.journal.indices where state.journal[journalIndex].taskID == task.id
                && state.journal[journalIndex].deliveryState == .proposed {
                state.journal[journalIndex].deliveryState = .cancelled
            }
            enqueue(task.id)
        }
    }

    func currentFindings(
        _ findings: [OrchestrationFinding], revisions: [OrchestrationTaskID: Int],
    ) throws -> [OrchestrationFinding] {
        // Findings for tasks that were not part of this assessment are dropped, not fatal: the
        // coordinator may echo a task from the chat or the state snapshot.
        findings.filter { finding in
            let id = OrchestrationTaskID(rawValue: finding.taskID)
            guard let revision = revisions[id] else { return false }
            return revision == state.tasks.first(where: { $0.id == id && !$0.isArchived })?.snapshot.revision
        }
    }
}
