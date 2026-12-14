import ClaudeCLIAdapter
import CoreDomain
import Foundation
import OrchestrationFeature

extension ClaudeTranscript {
    /// When the user last wrote to this session themself (`OrchestrationUserTurn`): a prompt of
    /// their own at the input line or an answer in a question dialog, not one the Cockpit entered on
    /// its own there. Relays over the tile's socket, compactions and goal continuations are no
    /// prompts at all (`ClaudeTranscript.Prompt`).
    func userTurnAt(in session: SessionID) -> Date? {
        var inputs = prompts.map { OrchestrationUserTurn.Input(text: $0.text, at: $0.date) }
        if let dialogAnsweredAt {
            inputs.append(.init(text: nil, at: dialogAnsweredAt))
        }
        inputs.sort { $0.at < $1.at }
        return OrchestrationUserTurn.newestOwn(inputs, session: session).map { inputs[$0].at }
    }
}

/// The freshest reading of when the user last wrote to a session themself, for the decision guard
/// (`OrchestrationTaskSnapshot.asksUser`). Claude's transcript monitor reads it every few seconds;
/// every runtime also reports it with its orchestration snapshot, which the guard reads anyway.
@MainActor
enum SessionUserTurns {
    static func latest(_ sessionID: SessionID?) -> Date? {
        sessionID.flatMap { ClaudeActivityMonitor.shared.userTurns[$0] }
    }

    /// What ends a coordinator's "decision required" for a Claude session: the user's own turn, or a later
    /// turn after which the session asks nothing any more. The bmos lead (26.10.2026) went on with peer
    /// notes for hours after the decision was raised, asked nothing, and still showed "wartet auf dich".
    @MainActor static func decisionTurn(_ sessionID: SessionID) -> Date? {
        let monitor = ClaudeActivityMonitor.shared
        let attention = monitor.attention[sessionID]
        return decisionTurn(
            own: monitor.userTurns[sessionID], later: monitor.latestUserTurn[sessionID],
            asksNow: attention.map { $0.question != nil || $0.dialog != nil || $0.flag?.marker == .decision } ?? true,
        )
    }

    static func decisionTurn(own: Date?, later: Date?, asksNow: Bool) -> Date? {
        guard !asksNow, let later else { return own }
        return max(own ?? later, later)
    }
}

extension OrchestrationTask {
    /// The freshest reading of the user's last own turn in the task's session.
    @MainActor var latestUserTurn: Date? {
        SessionUserTurns.latest(responsibleSession?.sessionID)
    }
}
