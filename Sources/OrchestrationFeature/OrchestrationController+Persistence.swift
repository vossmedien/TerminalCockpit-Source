import CoreDomain
import Foundation
import PersistenceAPI

extension OrchestrationController {
    /// These callers roll back tasks/settings, not concurrent chat intake or serialized lead bindings.
    func restoreAfterFailedSave(_ previous: OrchestrationState) {
        var restored = previous
        restored.chat = state.chat
        restored.projectLeadCampaigns = state.projectLeadCampaigns
        restored.settings.projectLeads = state.settings.projectLeads
        restored.settings.projectLeadAssignments = state.settings.projectLeadAssignments
        restored.revision = state.revision
        state = restored
    }

    /// Saves in order. Each save builds on the revision the previous one actually stored.
    func persist() async throws {
        var next = state
        next.revision += 1
        state = try next.bounded()
        let value = state
        let previous = saveTask
        let persistence = persistence
        let task = Task {
            let precedingRevision: Int
            if let previous {
                do {
                    precedingRevision = try await previous.value
                } catch let conflict as OrchestrationPersistenceError {
                    // Someone else wrote a newer state: overwriting it would lose that work.
                    if case .revisionConflict = conflict {
                        throw conflict
                    }
                    precedingRevision = try await persistence.loadOrchestration().revision
                } catch {
                    // The earlier attempt never reached durable storage. Rebase this full
                    // in-memory snapshot on the persisted revision instead of poisoning the queue.
                    precedingRevision = try await persistence.loadOrchestration().revision
                }
            } else {
                precedingRevision = value.revision - 1
            }
            var toSave = value
            toSave.revision = precedingRevision + 1
            try await persistence.saveOrchestration(toSave)
            return toSave.revision
        }
        saveTask = task
        let savedRevision = try await task.value
        if state.revision == value.revision {
            state.revision = savedRevision
        }
    }
}
