import CoreDomain
import Foundation

/// Which messages in a session's conversation the user wrote themself: what they typed or pasted in
/// the tile and what the Cockpit types for them as it is (an answer from a card or the iPhone, a
/// reply "Nachricht des Nutzers über Terminal Cockpit"). Not the user's: the orchestrator's
/// follow-up tasks, briefs and handoffs, texts of the orchestrator or the Cockpit with their header
/// (ADR 0027), "[Cockpit]" notices, the note an Escape writes, a compaction's summary, a runtime's
/// own context records such as a goal continuation, and what the Cockpit entered on its own
/// (`OrchestrationAutomaticInputs`: YOLO's "ja" and the options it pressed). Another session's
/// message is not the user's either, even when it reports a decision of theirs: it is an agent's
/// claim, and the coordinator judges it from the session's own reply. Relays over a Claude tile's
/// socket never reach this list; its transcript marks them as meta records.
public enum OrchestrationUserTurn {
    public static func isUsersOwn(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isQuestionReply(trimmed) {
            return true
        }
        return !notTheUsers.contains { trimmed.hasPrefix($0) }
    }

    static func isQuestionReply(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(questionReply)
    }

    /// Codex's record of the user answering a question the session asked in its own dialog.
    static let questionReply = "<send_user_message_question_reply>"

    static let notTheUsers = [
        "<", "[Cockpit", "[Orchestrator", "[Terminal Cockpit", "Terminal Cockpit: Folgeauftrag",
        "Auftrag vom Terminal-Cockpit-Orchestrator", "Du übernimmst die Arbeit der", "# AGENTS.md instructions",
        "[Request interrupted", "This session is being continued from a previous conversation",
    ]

    /// One entry at a session's input: a text, or an answer given by key (`text` nil). It was entered
    /// at `at`, which counts as the user's turn; a runtime that dates it only by its turn gives the
    /// turn's start as `since`, the earliest it can have been entered.
    public struct Input: Equatable, Sendable {
        public let text: String?
        public let at: Date
        public let since: Date

        public init(text: String?, at: Date, since: Date? = nil) {
            self.text = text
            self.at = at
            self.since = min(since ?? at, at)
        }
    }

    /// The position of the newest input the user gave themself, among `inputs` oldest first. Each
    /// automatic entry the Cockpit noted for the session accounts for one matching input only, so
    /// the user's own "ja" right after YOLO's still counts.
    public static func newestOwn(
        _ inputs: [Input], session: SessionID, automatic: OrchestrationAutomaticInputs = .shared,
    ) -> Int? {
        var entries = automatic.entries(for: session)
        var newest: Int?
        for (position, input) in inputs.enumerated() {
            if let text = input.text, !isUsersOwn(text) {
                continue
            }
            if let entry = entries.firstIndex(where: { $0.accounts(for: input) }) {
                entries.remove(at: entry)
                continue
            }
            newest = position
        }
        return newest
    }
}
