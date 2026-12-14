import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Reads native state for selected sessions while coordination stays paused.
    /// This does not start the coordinator model or deliver worker messages.
    func refreshSelectedSnapshots() async {
        guard didLoad, state.settings.enabled, isPaused, !isRefreshingSnapshots else { return }
        let selected = Set(state.settings.selectedSessions)
        let ids = state.tasks.filter {
            !$0.isArchived && $0.responsibleSession.map { selected.contains($0) } == true
        }.map(\.id)
        guard !ids.isEmpty else { return }

        isRefreshingSnapshots = true
        defer { isRefreshingSnapshots = false }
        let expectedGeneration = generation
        let changed = await refresh(ids, generation: expectedGeneration)
        guard expectedGeneration == generation, isPaused, state.settings.enabled, !Task.isCancelled else { return }

        // A fresh native snapshot does not prove that an earlier model assessment still applies.
        for id in changed.keys {
            guard let index = state.tasks.firstIndex(where: { $0.id == id }) else { continue }
            state.tasks[index].snapshot.status = .unknown
            state.tasks[index].snapshot.currentStep = nil
            state.tasks[index].snapshot.evidence = []
            if state.tasks[index].source.kind == .explicitInstruction {
                dependencyRefreshes.insert(id)
            }
        }
        do { try await persist() } catch { fail(error) }
    }
}

extension OrchestrationController {
    /// The native revision the coordinator last judged, from a proposal or from a judgement without one:
    /// only proposals reach the journal, so a quiet task counted as unassessed and every refresh, even
    /// one without an event, started another model turn for it (TC#155).
    func persistedAssessedRevision(at index: Int) -> String? {
        let task = state.tasks[index]
        guard task.source.kind == .nativeGoal,
              task.snapshot.assessedRevision == task.snapshot.revision || state.journal.contains(where: {
                  $0.taskID == task.id && $0.sourceRevision == task.snapshot.revision
                      && $0.policyRevision == state.settings.policy.version
              }) else { return nil }
        return task.source.revision
    }
}
