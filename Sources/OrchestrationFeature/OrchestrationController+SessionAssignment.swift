import CoreDomain
import Foundation

public extension OrchestrationController {
    func setContext(_ context: OrchestrationSessionContext) {
        contexts[context.identity] = context
        startQuotaMonitoring()
    }

    /// Durable assignment is independent of transport, visibility and the coordinator's pause.
    /// Pending sessions have no connected context and cannot receive automatic deliveries.
    func assignSessions(_ sessions: [OrchestrationSessionContext]) async {
        await bootstrap()
        guard didLoad else { return }
        var changed = false
        for session in sessions {
            let assigned = await assignSession(session)
            changed = assigned || changed
        }
        if changed {
            generation += 1
            hasUnpersistedSessionAssignment = true
        }
        guard hasUnpersistedSessionAssignment else { return }
        let expectedGeneration = generation
        do {
            try await persist()
            if generation == expectedGeneration {
                hasUnpersistedSessionAssignment = false
            }
            if !isPaused {
                let selected = Set(state.settings.selectedSessions)
                var queued = Set(pending)
                for task in state.tasks where !task.isArchived {
                    if let identity = task.responsibleSession, contexts[identity] != nil,
                       selected.contains(identity), queued.insert(task.id).inserted {
                        pending.append(task.id)
                    }
                }
                scheduleEvaluation()
            }
        } catch { fail(error) }
    }
}

private extension OrchestrationController {
    func assignSession(_ session: OrchestrationSessionContext) async -> Bool {
        var changed = false
        let identity = session.identity
        if let thread = identity.threadID, thread == state.settings.orchestratorThreadID {
            return false
        }
        // A plain loop over one copy: per assigned session every task was checked in a closure that
        // pays an executor check per element (1711 sample: ~2 ms/s).
        let tasks = state.tasks
        var existing: Int?
        for index in tasks.indices
            where !tasks[index].isArchived && tasks[index].responsibleSession?.sessionID == identity.sessionID {
            existing = index
            break
        }
        // A reversibly archived orphan is restored by `reconcileOrphanedTasks`, never duplicated.
        guard existing != nil || !hasOrphanArchive(for: identity.sessionID) else { return false }
        var source: OrchestrationTaskSource?
        if existing == nil {
            source = await assignmentAfterWorkflowArchive(session)
            guard source != nil, !state.tasks.contains(where: {
                !$0.isArchived && $0.responsibleSession?.sessionID == identity.sessionID
            }) else { return false }
        }
        if let existing {
            changed = bindPendingAssignment(at: existing, to: identity)
        }
        let assigned = existing.flatMap { state.tasks[$0].responsibleSession } ?? identity
        if !state.settings.selectedSessions.contains(assigned) {
            state.settings.selectedSessions.append(assigned)
            changed = true
        }
        if let source {
            state.tasks.append(OrchestrationTask(
                source: source,
                projectReferences: [session.workingDirectory.path], responsibleSession: identity,
                involvedSessions: [identity], snapshot: .init(revision: 0, capturedAt: Date()),
                modelStrategy: .init(kind: .automatic, selection: session.model),
            ))
            changed = true
        }
        return changed
    }

    func bindPendingAssignment(at index: Int, to identity: OrchestrationSessionIdentity) -> Bool {
        guard let old = state.tasks[index].responsibleSession, old != identity,
              old.threadID == nil || old.threadID == identity.threadID,
              old.runtimeIdentifier == "unconnected", contexts[old] == nil else { return false }
        state.settings.selectedSessions.removeAll { $0 == old }
        state.tasks[index].responsibleSession = identity
        if !state.tasks[index].involvedSessions
            .contains(identity) {
            state.tasks[index].involvedSessions.append(identity)
        }
        return true
    }
}
