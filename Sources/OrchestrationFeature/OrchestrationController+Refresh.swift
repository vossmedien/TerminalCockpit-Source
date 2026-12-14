import CoreDomain
import Foundation

extension OrchestrationController {
    func recordFreshSnapshot(_ fresh: OrchestrationRuntimeSnapshot, at index: Int) -> Bool {
        let id = state.tasks[index].id
        let previousRevision = snapshots[id]?.revision ?? state.tasks[index].source.revision
        let runtimeChanged = previousRevision != fresh.revision
        let assessmentMissing = (
            state.tasks[index].source.kind == .nativeGoal
                && persistedAssessedRevision(at: index) != fresh.revision,
        ) || (
            state.tasks[index].snapshot.recordsUserDecision
                && state.tasks[index].snapshot.assessedRevision != state.tasks[index].snapshot.revision
        )
        let dependencyChanged = dependencyRefreshes.remove(id) != nil
        let quietLead = skipsIdleProjectLeadAssessment(
            fresh, task: state.tasks[index], previous: snapshots[id], informationChanged: dependencyChanged,
        )
        // A restored session can recover without changing its native revision.
        let connectionRecovered = state.tasks[index].snapshot.blocker?.kind == .runtime
        let reviewsDecision = noteUserTurn(of: fresh, at: index)
        if runtimeChanged || dependencyChanged || connectionRecovered {
            reconcileConfiguredModel(at: index, snapshot: fresh)
            state.tasks[index].snapshot.revision += 1
            updateTask(at: index, snapshot: fresh)
            if runtimeChanged {
                enqueueDependents(of: id)
            }
        }
        snapshots[id] = fresh
        state.tasks[index].snapshot.lastRelevantChange = fresh.recentMessages.last
        state.tasks[index].snapshot.subagents = fresh.subagents
        refreshWorkPackageExecutions(parentTaskID: id, snapshot: fresh)
        state.tasks[index].snapshot.capturedAt = fresh.capturedAt
        state.tasks[index].snapshot.isFresh = true
        return !quietLead && (runtimeChanged || dependencyChanged || connectionRecovered || assessmentMissing
            || reviewsDecision || needsIndependentWorkReview(id, snapshot: fresh))
    }

    /// Reattachment and unchanged idle metadata are reads, not reasons for a coordinator model turn.
    /// Claimed information, new user input and a just-finished native turn still enter normal assessment.
    func skipsIdleProjectLeadAssessment(
        _ fresh: OrchestrationRuntimeSnapshot, task: OrchestrationTask,
        previous: OrchestrationRuntimeSnapshot?, informationChanged: Bool,
    ) -> Bool {
        guard !informationChanged, task.source.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              fresh.goal == nil, fresh.goalStatus == nil, fresh.turnListRead,
              fresh.activeTurnID == nil, previous?.activeTurnID == nil, fresh.questionOccurrenceID == nil,
              ["idle", "active"].contains(fresh.status), !task.snapshot.recordsUserDecision,
              fresh.backgroundWork?.running.isEmpty != false,
              fresh.subagents?.items.contains(where: { $0.status == "active" }) != true,
              let identity = task.responsibleSession, fresh.identity == identity,
              let lead = projectLead(for: identity.projectID), lead.sessionID == identity.sessionID,
              lead.accountID == identity.accountID, lead.threadID == identity.threadID else { return false }
        if let userTurn = fresh.lastUserTurnAt,
           userTurn > (task.snapshot.lastUserTurnAt ?? task.snapshot.capturedAt) {
            return false
        }
        return true
    }

    func refresh(
        _ ids: [OrchestrationTaskID], generation expectedGeneration: Int,
    ) async -> [OrchestrationTaskID: OrchestrationRuntimeSnapshot] {
        var changed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot] = [:]
        for id in ids {
            guard generation == expectedGeneration, !Task.isCancelled else { return changed }
            guard let index = liveTaskIndex(for: id),
                  let identity = state.tasks[index].responsibleSession,
                  state.settings.selectedSessions.contains(identity)
            else { continue }
            guard let context = contexts[identity] else {
                if recordRefreshFailure(
                    at: index,
                    summary: String(localized: "Die ausgewählte Session ist noch nicht verbunden.", bundle: .main),
                ) {
                    OrchestrationLog.logger
                        .notice("no context for session \(identity.sessionID.rawValue, privacy: .public)")
                }
                continue
            }
            do {
                let fresh = try await boundedSnapshot(for: context)
                guard generation == expectedGeneration, !Task.isCancelled,
                      state.settings.selectedSessions.contains(identity), contexts[identity] == context,
                      let current = liveTaskIndex(for: id),
                      state.tasks[current].responsibleSession == identity else { continue }
                let currentIndex = taskIndex(for: fresh, replacing: current)
                if recordFreshSnapshot(fresh, at: currentIndex) {
                    changed[state.tasks[currentIndex].id] = fresh
                }
            } catch {
                guard generation == expectedGeneration, state.settings.selectedSessions.contains(identity),
                      contexts[identity] == context, let current = liveTaskIndex(for: id),
                      state.tasks[current].responsibleSession == identity else {
                    continue
                }
                if recordRefreshFailure(at: current, summary: error.localizedDescription) {
                    logSnapshotFailure(identity, error)
                    notice = error.localizedDescription
                }
            }
        }
        return changed
    }

    /// Polling continues, but a persistent connection failure keeps its onset and logs/notices once.
    @discardableResult
    func recordRefreshFailure(at index: Int, summary: String) -> Bool {
        state.tasks[index].snapshot.isFresh = false
        let blocker = state.tasks[index].snapshot.blocker
        guard blocker?.kind != .runtime || blocker?.summary != summary else { return false }
        state.tasks[index].snapshot.blocker = .init(kind: .runtime, summary: summary, observedAt: Date())
        return true
    }

    private func logSnapshotFailure(_ identity: OrchestrationSessionIdentity, _ error: Error) {
        let reason = error.localizedDescription
        OrchestrationLog.logger.error(
            "snapshot failed for \(identity.sessionID.rawValue, privacy: .public): \(reason, privacy: .public)",
        )
    }

    /// Lazy index from task ID to its position in `state.tasks`, invalidated on every `state` mutation.
    func taskIndex(for id: OrchestrationTaskID) -> Int? {
        let tasks = state.tasks
        if let tasksByID {
            return tasksByID[id]
        }
        var index: [OrchestrationTaskID: Int] = [:]
        index.reserveCapacity(tasks.count)
        for (offset, task) in tasks.enumerated() where index[task.id] == nil {
            index[task.id] = offset
        }
        tasksByID = index
        return index[id]
    }

    func liveTaskIndex(for id: OrchestrationTaskID) -> Int? {
        guard let index = taskIndex(for: id), !state.tasks[index].isArchived else { return nil }
        return index
    }

    func task(for id: OrchestrationTaskID) -> OrchestrationTask? {
        taskIndex(for: id).map { state.tasks[$0] }
    }
}
