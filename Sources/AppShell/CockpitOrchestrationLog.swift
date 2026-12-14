import CoreDomain
import os

/// App-side steps of the coordinator (resume, reconnect) in the unified log.
enum CockpitOrchestrationLog {
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "orchestration")

    /// The audit line for a renamed or relocated project: IDs and counts, never the path or name.
    static func projectUpdated(id: String, relocated: Bool, sessions: Int, worktrees: Int) {
        let message = "project \(id) updated, relocated \(relocated), "
            + "sessions \(sessions), worktrees \(worktrees)"
        logger.notice("\(message, privacy: .public)")
    }

    /// Its message may name a path, so the log keeps the session, the kind of recovery and a fixed reason code.
    static func restoreFailed(_ session: SessionID, _ failure: WorkspaceRestorationFailure) {
        let line = restoreFailedLine(session, failure)
        logger.error("\(line, privacy: .public)")
    }

    static func restoreFailedLine(_ session: SessionID, _ failure: WorkspaceRestorationFailure) -> String {
        let id = session.rawValue.uuidString, recovery = String(describing: failure.recovery)
        let reason = failure.workingDirectoryRemoved ? "worktree_missing" : "other"
        return "restore of \(id) failed, recovery \(recovery), reason \(reason)"
    }
}
