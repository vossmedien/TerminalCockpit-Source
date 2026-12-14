import CoreDomain
import Foundation
import OSLog
import TerminalAPI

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

enum CodexProgramStatusSignal {
    static let key = "cockpit.signals.codex-osc7501"
    /// One line per report (`log stream --level info --predicate 'category == "Performance"'`).
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }
}
