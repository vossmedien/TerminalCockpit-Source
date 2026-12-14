import CoreDomain
import Foundation

public extension OrchestrationController {
    func canPauseGoalLoop(for identity: OrchestrationSessionIdentity) -> Bool {
        workAllowed() && !Task.isCancelled && !isPaused && state.settings.enabled && state.settings.mode == .steer
            && contexts[identity] != nil && state.settings.selectedSessions.contains(identity)
            && state.tasks.contains { !$0.isArchived && $0.responsibleSession == identity }
    }

    /// Read native truth through the orchestration reader, never through the command writer's
    /// authorization queue. Unknown, stale or changed evidence holds the pending pause.
    func confirmGoalLoopPause(_ observed: OrchestrationRuntimeSnapshot) async -> Bool {
        let identity = observed.identity, expectedGeneration = generation
        guard canPauseGoalLoop(for: identity), let context = contexts[identity] else { return false }
        let readStartedAt = Date()
        guard let confirmed = try? await runtime.snapshot(for: context), !Task.isCancelled,
              generation == expectedGeneration, contexts[identity] == context,
              canPauseGoalLoop(for: identity),
              confirmed.capturedAt >= readStartedAt,
              confirmed.goalReadStartedAt.map({ $0 >= readStartedAt }) == true else { return false }
        return OrchestrationGoalLoop.pauseIsCurrent(observed, confirmed: confirmed)
    }

    /// Fresh display evidence with its binding and goal identity, from the same latest read as the getters.
    func nativeDisplaySnapshots(observedAfter cutoff: Date) -> [SessionID: OrchestrationRuntimeSnapshot] {
        var result: [SessionID: OrchestrationRuntimeSnapshot] = [:]
        for task in state.tasks where !task.isArchived {
            guard let identity = task.responsibleSession,
                  let snapshot = latestSnapshot(task: task.id, session: identity.sessionID),
                  snapshot.identity == identity, snapshot.capturedAt >= cutoff else { continue }
            if result[identity.sessionID].map({ $0.capturedAt >= snapshot.capturedAt }) == true {
                continue
            }
            result[identity.sessionID] = snapshot
        }
        return result
    }
}
