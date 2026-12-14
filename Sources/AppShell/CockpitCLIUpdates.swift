import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// Claude Code updates itself, but a running session keeps its old build. A session that rests
/// (nothing running, nobody waiting for it) restarts on the new build and resumes its conversation.
@MainActor
enum CockpitCLIUpdates {
    static let checkInterval: TimeInterval = 5 * 60
    static var lastCheck: Date?
    static var restarted: [SessionID: Date] = [:]

    static func isDue(now: Date = Date()) -> Bool {
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= checkInterval
    }

    /// Persistence key of the tile's host process, the same key the PTY host logs as `started <key>`.
    static func logRestart(_ name: String, on agent: String, _ to: String, key: String?) {
        let key = key ?? "-"
        CockpitOrchestrationLog.logger.notice(
            "restarting \(name, privacy: .public) on \(agent, privacy: .public) \(to) key \(key, privacy: .public)",
        )
    }
}

extension CockpitRootView {
    func restartSessionsOnOutdatedClaude(now: Date = Date()) async {
        guard CockpitCLIUpdates.isDue(now: now) else { return }
        CockpitCLIUpdates.lastCheck = now
        let resting = restingClaudeSessions(now: now)
        guard !resting.isEmpty else { return }
        let environment = ProcessInfo.processInfo.environment
        let pids = resting.map(\.1)
        let (current, running) = await Task.detached(priority: .utility) {
            (
                ClaudeExecutableVersion.currentPath(environment: environment),
                pids.map(ClaudeExecutableVersion.executablePath(of:)),
            )
        }.value
        guard let current else { return }
        for ((session, pid), path) in zip(resting, running) {
            // Its own slot runs beside sleep and close upkeep: the process must still be the one read.
            guard let path, ClaudeExecutableVersion.isOutdated(running: path, current: current),
                  let runtime = runtimeStore.runtime(for: session.id),
                  runtime.lifecycle.isRunning, runtime.lifecycle.processIdentifier == pid,
                  // Earlier restarts took seconds each: a turn may have begun since the list was read.
                  stillRests(session)
            else { continue }
            CockpitCLIUpdates.restarted[session.id] = now
            let from = ClaudeExecutableVersion.version(of: path)
            let to = ClaudeExecutableVersion.version(of: current)
            CockpitCLIUpdates.logRestart(session.project, on: "Claude", to, key: runtime.lifecycle.persistenceKey)
            CockpitLoopSlotWatchdog.step("restart \(session.id.rawValue.uuidString.prefix(8))")
            try? await runtime.lifecycle.stop()
            // Close and sleep upkeep run in a parallel slot: a tile closed meanwhile stays closed.
            await restoreClaudeSession(session, focusAfterRestore: false, stillWanted: { current in
                workspaceSessions.contains { $0.id == current.id } && workspaceTiles.isVisible(current.id)
            })
            let note = String(
                localized: "**Aktualisiert** · \(session.project) · \(session.session): Claude Code \(from) → \(to)",
                bundle: .main,
            )
            await orchestration?.noteInChat(note)
        }
    }

    /// Fresh status right before a restart; the resting list was read before slower stops.
    func stillRests(_ session: WorkspaceSession) -> Bool {
        [.ready, .done].contains(sessionStatus(for: session))
    }

    private func restingClaudeSessions(now: Date) -> [(WorkspaceSession, Int32)] {
        let statuses = sessionPresentationFacts().statuses
        return workspaceSessions.compactMap { session -> (WorkspaceSession, Int32)? in
            guard session.isClaudeSession, workspaceTiles.isVisible(session.id),
                  let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
                  let pid = lifecycle.processIdentifier,
                  // A restart ends background work; unknown work may be running.
                  ClaudeActivityMonitor.shared.work[session.id] != nil,
                  statuses[session.id].map({ [.ready, .done].contains($0) }) == true,
                  CockpitCLIUpdates.restarted[session.id].map({ now.timeIntervalSince($0) > 30 * 60 }) ?? true
            else { return nil }
            return (session, pid)
        }
    }
}
