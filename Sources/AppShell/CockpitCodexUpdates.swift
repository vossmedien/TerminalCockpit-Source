import ClaudeCLIAdapter
import CodexRuntime
import CoreDomain
import Foundation

/// Codex asks at every start whether to update, and a worker tile waited on that question with
/// its brief unsent (29.09.2026: two AhoiBrowser delegations ended without a result). Tiles start
/// without the question; the Cockpit runs Codex's own `codex update` every few hours and moves
/// resting tiles to the new build, as it does for Claude Code.
@MainActor
enum CockpitCodexUpdates {
    static let updateInterval: TimeInterval = 6 * 60 * 60
    static let firstUpdateDelay: TimeInterval = 2 * 60
    static let checkInterval: TimeInterval = 5 * 60
    static let launchedAt = Date()
    static var lastUpdate: Date?
    static var lastCheck: Date?
    static var updating = false
    static var restarted: [SessionID: Date] = [:]

    static func updateIsDue(now: Date) -> Bool {
        guard !updating, now.timeIntervalSince(launchedAt) >= firstUpdateDelay else { return false }
        return lastUpdate.map { now.timeIntervalSince($0) >= updateInterval } ?? true
    }

    static func checkIsDue(now: Date) -> Bool {
        lastCheck.map { now.timeIntervalSince($0) >= checkInterval } ?? true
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
    func keepCodexUpdated(now: Date = Date()) async {
        await updateCodexIfDue(now: now)
        await restartSessionsOnOutdatedCodex(now: now)
        await moveAppServersToCurrentCodex(now: now)
    }

    private func updateCodexIfDue(now: Date) async {
        guard CockpitCodexUpdates.updateIsDue(now: now) else { return }
        CockpitCodexUpdates.updating = true
        CockpitCodexUpdates.lastUpdate = now
        defer { CockpitCodexUpdates.updating = false }
        let environment = ProcessInfo.processInfo.environment
        let (before, after, succeeded) = await Task.detached(priority: .utility) {
            let before = CodexSelfUpdate.currentExecutablePath(environment: environment)
            let succeeded = before.map { CodexSelfUpdate.run(executable: $0) } ?? false
            return (before, CodexSelfUpdate.currentExecutablePath(environment: environment), succeeded)
        }.value
        let from = before.flatMap(CodexSelfUpdate.release(of:)) ?? "?"
        let to = after.flatMap(CodexSelfUpdate.release(of:)) ?? "?"
        let outcome = succeeded ? "ran" : "failed"
        CockpitOrchestrationLog.logger.notice(
            "codex update \(outcome, privacy: .public): \(from, privacy: .public) -> \(to, privacy: .public)",
        )
    }

    /// A Codex tile that rests (nothing running, nobody waiting for it) restarts on the new build
    /// and resumes its thread, like a Claude tile on a new Claude Code build.
    private func restartSessionsOnOutdatedCodex(now: Date) async {
        guard CockpitCodexUpdates.checkIsDue(now: now) else { return }
        CockpitCodexUpdates.lastCheck = now
        let statuses = sessionPresentationFacts().statuses
        let resting = workspaceSessions.compactMap { session -> (WorkspaceSession, Int32)? in
            guard !session.isClaudeSession, workspaceTiles.isVisible(session.id),
                  let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
                  let pid = lifecycle.processIdentifier,
                  statuses[session.id].map({ [.ready, .done].contains($0) }) == true,
                  CockpitCodexUpdates.restarted[session.id].map({ now.timeIntervalSince($0) > 30 * 60 }) ?? true
            else { return nil }
            return (session, pid)
        }
        guard !resting.isEmpty else { return }
        let environment = ProcessInfo.processInfo.environment
        let pids = resting.map(\.1)
        let (current, running) = await Task.detached(priority: .utility) {
            (
                CodexSelfUpdate.currentExecutablePath(environment: environment),
                pids.map(ClaudeExecutableVersion.executablePath(of:)),
            )
        }.value
        guard let current else { return }
        for ((session, pid), path) in zip(resting, running) {
            // The process must still be the one read and still rest: earlier restarts took seconds.
            guard let path, CodexSelfUpdate.isOutdated(running: path, current: current),
                  let runtime = runtimeStore.runtime(for: session.id),
                  runtime.lifecycle.isRunning, runtime.lifecycle.processIdentifier == pid,
                  stillRests(session)
            else { continue }
            CockpitCodexUpdates.restarted[session.id] = now
            let from = CodexSelfUpdate.release(of: path) ?? "?"
            let to = CodexSelfUpdate.release(of: current) ?? "?"
            CockpitCodexUpdates.logRestart(session.project, on: "Codex", to, key: runtime.lifecycle.persistenceKey)
            try? await runtime.lifecycle.stop()
            await restore(session, focusAfterRestore: false)
            let note = String(
                localized: "**Aktualisiert** · \(session.project) · \(session.session): Codex \(from) → \(to)",
                bundle: .main,
            )
            await orchestration?.noteInChat(note)
        }
    }
}
