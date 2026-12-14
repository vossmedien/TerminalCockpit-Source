import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// Restarts without progress per tile (TC#144), kept across launches: an app restart that starts the worker
/// anew is one of them. The count itself is `OrchestrationRestartWatch`; past its threshold the stalled-goal
/// pass opens one episode (`docs/adr/0066-limit-resume-and-restart-stall.md`).
extension CockpitStalledGoals {
    static let restartWatchesKey = "cockpit.goal-stall.restart-watches"

    static func restartWatch(_ session: SessionID, defaults: UserDefaults = .cockpit) -> OrchestrationRestartWatch? {
        OrchestrationRestartWatch.decoded(defaults.data(forKey: restartWatchesKey))[session.rawValue.uuidString]
    }

    static func storeRestartWatch(_ watch: OrchestrationRestartWatch, for session: SessionID, keeping: [SessionID]) {
        let data = UserDefaults.cockpit.data(forKey: restartWatchesKey)
        let present = Set(keeping.map(\.rawValue.uuidString))
        UserDefaults.cockpit.set(
            OrchestrationRestartWatch.encoded(watch, for: session.rawValue.uuidString, into: data, keeping: present),
            forKey: restartWatchesKey,
        )
    }
}

extension CockpitRootView {
    /// Every new process of a bound worker counts, unless output, a tool result or a commit came since the
    /// last one. A reattached process keeps its identifier and is no restart.
    func observeRestarts(
        _ session: WorkspaceSession, task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot?,
        counting: Bool,
    ) async -> OrchestrationRestartWatch? {
        let source = task.id.rawValue.uuidString
        let stored = CockpitStalledGoals.restartWatch(session.id).flatMap { $0.source == source ? $0 : nil }
        guard case let .running(process)? = runtimeStore.runtime(for: session.id)?.lifecycle.state else {
            return stored
        }
        var watch = stored ?? .init(source: source)
        var progress = snapshot?.restartProgress ?? .init()
        if watch.process != process {
            progress.commit = try? await GitWorkspaceService(executor: CockpitGitWorkspace.executor)
                .text(URL(fileURLWithPath: session.path), ["rev-parse", "--verify", "HEAD"])
        }
        watch.observe(process: process, progress: progress, counting: counting)
        if watch != stored {
            CockpitStalledGoals.storeRestartWatch(watch, for: session.id, keeping: workspaceSessions.map(\.id))
        }
        return watch
    }

    /// Once per loop: the episode holds the escalation, and only progress resets it.
    func noteRestartEscalation(
        _ restarts: inout OrchestrationRestartWatch?, episode: OrchestrationGoalStall, session: WorkspaceSession,
    ) {
        guard episode.restartsWithoutProgress != nil, var watch = restarts, watch.escalationDue else { return }
        watch.markEscalated()
        restarts = watch
        CockpitStalledGoals.storeRestartWatch(watch, for: session.id, keeping: workspaceSessions.map(\.id))
    }
}
