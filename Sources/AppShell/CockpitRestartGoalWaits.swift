import ClaudeCLIAdapter
import CoreDomain
import Foundation
import ProjectFeature

@MainActor
enum CockpitRestartGoalWaits {
    /// The wait (its `since`) each session was resumed for in this app run: one attempt per wait, also
    /// when the process start becomes known only later.
    static var resumedFor: [SessionID: Date] = [:]
    static let appLaunchedAt = ProcessAncestry.startDate(of: ProcessInfo.processInfo.processIdentifier)

    nonisolated static func waitsOnRestart(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["neustart", "neu start", "neu gestartet", "restart", "relaunch"].contains { lower.contains($0) }
    }

    /// The latest restart this session saw, nil when none is known.
    nonisolated static func restart(appLaunchedAt: Date?, processStartedAt: Date?) -> Date? {
        [appLaunchedAt, processStartedAt].compactMap(\.self).max()
    }

    /// `yieldsToSchedule`: the Cockpit's own pause of a wait that asks nothing of the user.
    nonisolated static func shouldResume(_ wait: ClaudeGoalWait, restart: Date?, resumedFor: Date?) -> Bool {
        guard let restart, wait.yieldsToSchedule, waitsOnRestart(wait.waitingFor) else { return false }
        return restart > wait.since && resumedFor != wait.since
    }

    nonisolated static func notice(restart: Date, appLaunchedAt: Date?, processStartedAt: Date?) -> String {
        let format = Date.ISO8601FormatStyle(timeZone: .current)
        let app = appLaunchedAt.map { $0.formatted(format) } ?? "unbekannt"
        let tile = processStartedAt.map { $0.formatted(format) } ?? "unbekannt"
        return "[Cockpit] Der Neustart, auf den du gewartet hast, ist erfolgt (\(restart.formatted(format))). "
            + "Die App läuft seit \(app), der Prozess dieser Kachel seit \(tile). Prüfe kurz den Stand und "
            + "setze dein Ziel fort; ist es weiter blockiert, melde den Blocker einmal deinem Lead."
    }
}

extension CockpitRootView {
    func settleStoredGoalWait(_ wait: ClaudeGoalWait, session: WorkspaceSession, transcript: ClaudeTranscript) async {
        if CockpitClaudeGoalLoops.isResumedElsewhere(transcript, wait: wait) {
            CockpitClaudeGoalWaits.set(nil, for: session.id)
            CockpitOrchestrationLog.logger.notice("goal wait over in \(session.project, privacy: .public)")
        } else {
            _ = await resumeGoalWaitAfterRestart(wait, session: session)
        }
    }

    /// From `pauseLoopingClaudeGoals` for a stored wait: true when the restart resumed it.
    func resumeGoalWaitAfterRestart(_ wait: ClaudeGoalWait, session: WorkspaceSession) async -> Bool {
        let processStartedAt = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
            .flatMap { CockpitProcessAncestryStarts.startDate(of: $0) }
        let appLaunchedAt = CockpitRestartGoalWaits.appLaunchedAt
        let restart = CockpitRestartGoalWaits.restart(appLaunchedAt: appLaunchedAt, processStartedAt: processStartedAt)
        guard CockpitRestartGoalWaits.shouldResume(
            wait, restart: restart, resumedFor: CockpitRestartGoalWaits.resumedFor[session.id],
        ), let restart else { return false }
        // Once per wait, also when the resume below is refused: the next pass must not retry it.
        CockpitRestartGoalWaits.resumedFor[session.id] = wait.since
        let tile = session.id.rawValue.uuidString
        CockpitOrchestrationLog.logger.notice(
            "goal wait on a restart resumed in \(session.project, privacy: .public) (\(tile, privacy: .public))",
        )
        await resumeClaudeGoal(session.id, answer: CockpitRestartGoalWaits.notice(
            restart: restart, appLaunchedAt: appLaunchedAt, processStartedAt: processStartedAt,
        ))
        return true
    }
}
