import CoreDomain
import Foundation

public extension OrchestrationController {
    /// A newly reattached session must not wait for every other transport's display read.
    /// Its original process/history binding is checked by the caller across the snapshot await.
    func refreshLiveStatus(
        for context: OrchestrationSessionContext, stillCurrent: () -> Bool = { true },
    ) async {
        let identity = context.identity
        guard stillCurrent(), !Task.isCancelled, contexts[identity] == context,
              state.settings.selectedSessions.contains(identity),
              let task = state.tasks.first(where: { !$0.isArchived && $0.responsibleSession == identity }),
              let snapshot = try? await boundedSnapshot(for: context),
              stillCurrent(), !Task.isCancelled, contexts[identity] == context,
              snapshot.identity == identity, state.settings.selectedSessions.contains(identity),
              state.tasks.contains(where: {
                  $0.id == task.id && !$0.isArchived && $0.responsibleSession == identity
              }), liveSnapshots[identity.sessionID].map({ $0.capturedAt <= snapshot.capturedAt }) ?? true
        else { return }
        let previous = liveSnapshots[identity.sessionID]
        liveSnapshots[identity.sessionID] = snapshot
        if Self.needsLiveAssessment(snapshot, previous: previous) {
            enqueue(task.id)
            enqueueDependents(of: task.id)
        }
        await consumeQuotaPauses(observedActive: snapshot)
        scheduleEvaluation()
    }

    /// Reads selected sessions even when a stalled goal emits no runtime event. A newly
    /// observed attention boundary enters the existing assessment queue, without resuming a goal.
    func refreshLiveStatuses() async {
        let expectedGeneration = generation
        let selected = Set(state.settings.selectedSessions)
        var result: [SessionID: OrchestrationRuntimeSnapshot] = [:]
        for task in state.tasks where !task.isArchived {
            guard let identity = task.responsibleSession, selected.contains(identity),
                  let context = contexts[identity],
                  let snapshot = try? await boundedSnapshot(for: context)
            else { continue }
            guard generation == expectedGeneration, !Task.isCancelled else { return }
            guard contexts[identity] == context, snapshot.identity == identity,
                  state.settings.selectedSessions.contains(identity),
                  state.tasks.contains(where: {
                      $0.id == task.id && !$0.isArchived && $0.responsibleSession == identity
                  }) else { continue }
            result[identity.sessionID] = snapshot
            if Self.needsLiveAssessment(snapshot, previous: liveSnapshots[identity.sessionID]) {
                enqueue(task.id)
                enqueueDependents(of: task.id)
            }
        }
        guard generation == expectedGeneration, !Task.isCancelled else { return }
        // A targeted reattachment read may finish while this sweep waits on another session.
        for (id, snapshot) in result {
            if let newer = liveSnapshots[id], newer.identity == snapshot.identity,
               newer.capturedAt > snapshot.capturedAt {
                result[id] = newer
            }
        }
        if result != liveSnapshots {
            liveSnapshots = result
        }
        for snapshot in result.values {
            await consumeQuotaPauses(observedActive: snapshot)
        }
        scheduleEvaluation()
    }
}

extension OrchestrationController {
    static func needsLiveAssessment(
        _ snapshot: OrchestrationRuntimeSnapshot, previous: OrchestrationRuntimeSnapshot?,
    ) -> Bool {
        guard OrchestrationTriageNativeState(snapshot).requiresAssessment else { return false }
        guard let previous else { return true }
        return OrchestrationTriageNativeState(snapshot) != OrchestrationTriageNativeState(previous)
            || snapshot.identity != previous.identity
    }

    /// The newer of the assessment snapshot and the display read.
    func latestSnapshot(task: OrchestrationTaskID, session: SessionID) -> OrchestrationRuntimeSnapshot? {
        let assessed = snapshots[task]
        guard let live = liveSnapshots[session] else { return assessed }
        guard let assessed else { return live }
        return live.capturedAt > assessed.capturedAt ? live : assessed
    }

    static let quotaResumeMarker = "↻"

    /// Goals the quota reserve paused continue once the account has quota again.
    func resumeQuotaPausedGoals(accountID: AccountID) async {
        let paused = state.journal.filter {
            $0.actionKind == .quotaPause && $0.deliveryState == .effective && $0.target.accountID == accountID
                && $0.outcome?.hasPrefix(Self.quotaResumeMarker) != true
        }
        guard !paused.isEmpty else { return }
        for decision in paused {
            guard let context = currentContext(forSession: decision.target.sessionID),
                  await (try? runtime.reactivatePausedGoal(for: context)) == true
            else { continue }
            changeDecision(decision.actionID) {
                $0.outcome = Self.quotaResumeMarker + " " + String(
                    localized: "Kontingent wieder verfügbar, Goal fortgesetzt.", bundle: .main,
                )
            }
        }
        try? await persist()
    }
}
