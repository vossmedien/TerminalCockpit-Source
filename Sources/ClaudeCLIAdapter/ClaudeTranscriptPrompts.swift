import Foundation

public extension ClaudeTranscript {
    /// A prompt entered at the session's input line, typed or pasted there by the user or by the
    /// Cockpit for them, or the user's text over the tile's socket (`ClaudeUserChannel`); a paste
    /// counts with its pasted text. Claude Code marks typed records with the origin "human"; older
    /// records have no origin. Not a prompt: another meta record (a relay over the tile's socket, a
    /// hook), another origin (another session, a task notification, a goal's
    /// "Goal set" continuation), the summary a compaction writes into the conversation, the
    /// "[Request interrupted …]" note of an Escape, and command records. Twenty compactions in three
    /// days of transcripts had the user's turn move to hours after their last prompt (30.09.2026).
    struct Prompt: Equatable, Sendable {
        public let text: String
        public let date: Date
    }
}

/// The newest prompts of a transcript, oldest first.
struct PromptTracker {
    static let limit = 16
    private(set) var prompts: [ClaudeTranscript.Prompt] = []

    mutating func observe(_ record: [String: Any], date: Date?) {
        guard let date, let text = Self.prompt(of: record) else { return }
        prompts.append(.init(text: text, date: date))
        if prompts.count > Self.limit {
            prompts.removeFirst()
        }
    }

    static func prompt(of record: [String: Any]) -> String? {
        if let text = ClaudePeerTranscript.userMessage(of: record) {
            return text
        }
        guard record["type"] as? String == "user", record["isMeta"] as? Bool != true else { return nil }
        if let origin = (record["origin"] as? [String: Any])?["kind"] as? String {
            guard origin == "human" else { return nil }
        } else if record["isCompactSummary"] as? Bool == true || record["isVisibleInTranscriptOnly"] as? Bool == true {
            return nil
        }
        let content = (record["message"] as? [String: Any])?["content"]
        let raw = content as? String ?? (content as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
        let text = unwrappingPastes(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("[Request interrupted") else { return nil }
        return text
    }

    /// A paste is recorded between `<pasted_content id="…">` tags; what counts is the pasted text.
    static func unwrappingPastes(_ text: String) -> String {
        guard text.contains("pasted_content") else { return text }
        return text.replacingOccurrences(
            of: #"</?pasted_content(\s[^>]*)?>"#, with: "", options: .regularExpression,
        )
    }
}
