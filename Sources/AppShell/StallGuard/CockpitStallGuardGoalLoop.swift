import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// A running goal the minute check should have paused and did not: its rounds keep naming the same wall
/// (`ClaudeGoalLoop`) or cannot meet it at all (`CockpitUnfulfillableGoals`). The watchdog names it, since a
/// busy tile is never idle long enough for its other rules (bb0f14be: 307 rounds in 2.5 h, 18.11.2026).
struct CockpitStallGuardGoalLoop: Equatable, Sendable {
    /// Stable per goal, so one stall stays one inbox entry from sweep to sweep.
    var since: Date
    var text: String
}

extension CockpitStallGuard {
    /// A looping goal or lost Cockpit tools, busy or not; only reported, the minute paths act.
    static func assessLoopOrTools(_ tile: Tile) -> Finding? {
        var finding = Finding(
            kind: .goalLoop, subject: tile.id.rawValue.uuidString, episode: .distantPast, label: tile.label,
            projectID: tile.projectID, sessionID: tile.id, reason: "", action: "", remedy: .report,
        )
        if let loop = tile.goalLoop {
            finding.episode = loop.since
            let text = String(loop.text.prefix(240))
            finding.reason = String(
                localized: "Das Ziel dreht sich seit \(stamp(loop.since)) in Runden, die es nicht erreichen: \(text)",
                bundle: .main,
            )
            finding.action = String(localized: "Den Blocker lösen oder das Ziel beenden.", bundle: .main)
        } else if let lost = tile.toolsLostSince {
            finding.kind = .toolsDisconnected
            finding.episode = lost
            finding.reason = String(
                localized: """
                Die Cockpit-Werkzeuge (terminal_cockpit) der Kachel sind seit \(stamp(lost)) getrennt; die \
                automatische Neuverbindung blieb ohne Wirkung.
                """,
                bundle: .main,
            )
            finding.action = String(
                localized: "In der Kachel /mcp reconnect terminal_cockpit ausführen oder sie neu starten.",
                bundle: .main,
            )
        } else {
            return nil
        }
        return finding
    }
}

extension CockpitRootView {
    /// A Claude goal the Cockpit paused (TC#52) leaves the open goals; the watchdog still names lost tools
    /// the reconnects did not mend, and a goal that kept running despite its `/goal clear`, also a loop's
    /// pause once its clears ran out (`CockpitPausedGoalClears`).
    func stallGuardPausedByCockpit(_ session: WorkspaceSession) -> Bool {
        guard session.isClaudeSession, !userPausedGoal(session),
              let wait = CockpitClaudeGoalWaits.wait(for: session.id), !wait.isManual else { return false }
        return wait.waitingFor.hasPrefix(CockpitUnfulfillableGoals.marker)
            || CockpitPausedGoalClears.exhausted(session.id)
    }

    /// What the watchdog reads from a running Claude goal's transcript besides its idle time.
    func stallGuardLoopAndTools(
        _ session: WorkspaceSession, turn: ClaudeTranscript,
    ) async -> (toolsLost: Date?, loop: CockpitStallGuardGoalLoop?) {
        var turn = turn
        if let conversation = session.threadID.flatMap(UUID.init(uuidString:)) {
            let directory = URL(fileURLWithPath: session.path)
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
            turn = await Task.detached(priority: .utility) { [turn] in
                var updated = turn
                updated.updateCockpitToolsConnection(
                    sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                )
                return updated
            }.value
        }
        // A working tile holds its reconnect back: no failed attempt to report yet (TC#357).
        if let lost = turn.cockpitToolsDisconnectedAt {
            let start = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
                .flatMap { CockpitProcessAncestryStarts.startDate(of: $0) } ?? .distantPast
            let hold = CockpitToolsReconnect.hold(
                of: turn, processStart: start, working: ClaudeActivityMonitor.shared.working.contains(session.id),
            )
            CockpitToolsReconnect.noteHold(hold, lost: lost, session: session.id)
        }
        let lost = CockpitToolsReconnect.unmended(turn.cockpitToolsDisconnectedAt)
        let since = turn.goalSetAt ?? turn.goalRounds.first?.start ?? Date()
        let wait = await loopingOrUnfulfillableGoalWait(session, transcript: turn)
        return (lost, wait.map { .init(since: since, text: $0.waitingFor) })
    }
}
