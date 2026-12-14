import CoreDomain
import Foundation
import OSLog
import TerminalAPI

/// Codex's program status (`OSC 7501` in the PTY output) as the tile's agent signal (TC#80 E4b,
/// ADR 0060). The handler belongs to this runtime's own terminal, so a report reaches only its tile;
/// Claude and OpenCode tiles keep their channels (hooks, screen) even if their output carried one.
extension WorkspaceSessionRuntime {
    func bindProgramStatus(_ terminal: any TerminalSession, board: AgentSignalBoard = .shared) {
        signalBoard = board
        (terminal as? any TerminalProgramStatusReporting)?.setProgramStatusHandler { [weak self] payload in
            self?.receiveProgramStatus(payload, board: board)
        }
    }

    /// A new launch or binding: the previous process's status no longer speaks for the tile. Without
    /// this a Codex report outlived a switch to Claude, and a relaunch's start screen (a trust dialog,
    /// a dialog before the hooks) went unread for up to two minutes.
    func withdrawProgramStatus() {
        signalBoard.withdraw(sessionID, channel: .programStatus)
    }

    func receiveProgramStatus(
        _ payload: String, board: AgentSignalBoard = .shared, defaults: UserDefaults = .standard, now: Date = Date(),
    ) {
        guard CodexProgramStatusSignal.isEnabled(defaults) else {
            board.withdraw(sessionID, channel: .programStatus)
            return
        }
        guard !ClaudeSessionSupport.isClaude(accountID), !OpenCodeSessionSupport.isOpenCodeAccount(accountID)
        else { return }
        board.receiveProgramStatus(payload, for: sessionID, at: now)
        let state = board.signal(for: sessionID).map { "\($0.state)" } ?? "none"
        let tile = String(sessionID.rawValue.uuidString.prefix(8))
        CodexProgramStatusSignal.logger.info(
            "agent-signal channel=programStatus tile=\(tile, privacy: .public) state=\(state, privacy: .public)",
        )
    }
}

/// The way back (TC#80 E4b): `defaults write de.exampleorg.TerminalCockpit cockpit.signals.codex-osc7501
/// -bool false` ignores Codex's program status from its next report on, so Codex tiles are read from
/// the screen again as before. On while the key is missing.
enum CodexProgramStatusSignal {
    static let key = "cockpit.signals.codex-osc7501"
    /// One line per report (`log stream --level info --predicate 'category == "Performance"'`).
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }
}
