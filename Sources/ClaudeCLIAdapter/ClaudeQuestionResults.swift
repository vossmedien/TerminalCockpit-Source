import CoreFoundation
import Foundation

/// Exact native dialog results, independent of the currently pending question or terminal text.
public enum ClaudeQuestionResults {
    public static func answeredToolUseIDs(in data: Data, sessionID: UUID) -> Set<String> {
        var asked = Set<String>(), answered = Set<String>()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: Data("AskUserQuestion".utf8)) != nil
                || line.range(of: Data("tool_result".utf8)) != nil,
                let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                record["isSidechain"] as? Bool != true,
                (record["sessionId"] as? String).flatMap(UUID.init(uuidString:)) == sessionID,
                let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]]
            else { continue }
            for block in blocks {
                if record["type"] as? String == "assistant", block["type"] as? String == "tool_use",
                   block["name"] as? String == "AskUserQuestion", let id = block["id"] as? String, !id.isEmpty {
                    asked.insert(id)
                } else if record["type"] as? String == "user", block["type"] as? String == "tool_result",
                          let id = block["tool_use_id"] as? String, asked.contains(id),
                          succeeds(block["is_error"]) {
                    answered.insert(id)
                }
            }
        }
        return answered
    }

    /// Replies of the main conversation that a later prompt followed, keyed by record ID; the value says
    /// whether the user answered: a prompt of their own followed, at once or after the notes, relays
    /// and goal feedback the session went on with first (a question still owed, answered late).
    /// A question at a turn end is over once the session took a new turn: dawous e0107c81 stayed
    /// "wartet" for 23 h after its answer, bmos 9130c520 after three further turns (26.10.2026).
    public static func continuedReplies(in data: Data, sessionID: UUID) -> [String: Bool] {
        var pending: [String] = [], unanswered: [String] = [], continued: [String: Bool] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            let isUser = line.range(of: Data(#""type":"user""#.utf8)) != nil
            guard isUser || line.range(of: Data(#""type":"assistant""#.utf8)) != nil,
                  let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  record["isSidechain"] as? Bool != true,
                  (record["sessionId"] as? String).flatMap(UUID.init(uuidString:)) == sessionID
            else { continue }
            if record["type"] as? String == "assistant" {
                if let id = record["uuid"] as? String, !id.isEmpty {
                    pending.append(id)
                }
                continue
            }
            guard record["type"] as? String == "user", let prompt = promptText(record) else { continue }
            let own = ClaudePeerTranscript.userMessage(of: record) != nil
                || (record["isMeta"] as? Bool != true && !prompt.hasPrefix("[Cockpit")
                    && !prompt.hasPrefix("Stop hook feedback"))
            for id in own ? unanswered + pending : pending {
                continued[id] = own
            }
            unanswered = own ? [] : unanswered + pending
            pending.removeAll()
        }
        return continued
    }

    /// The text of a prompt record, as the transcript itself reads one (`ClaudeTranscript.userText`); nil
    /// for tool results, for local slash commands (`/goal clear`, `/usage`) with their caveat and for a
    /// compaction's summary, which start no turn and so carry no question on. The summary is a plain
    /// user record: read as a prompt it answered every question still owed (lead FBA3B6, 17.11.2026
    /// 17:34 UTC, resolved in the Inbox by a compaction).
    private static func promptText(_ record: [String: Any]) -> String? {
        guard record["isCompactSummary"] as? Bool != true, record["isVisibleInTranscriptOnly"] as? Bool != true
        else { return nil }
        let content = (record["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("<") || trimmed.hasPrefix("Caveat: The messages below") ? nil : trimmed
        }
        guard let blocks = content as? [[String: Any]],
              let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String
        else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func succeeds(_ flag: Any?) -> Bool {
        guard let flag, !(flag is NSNull) else { return true }
        guard let value = flag as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return !value.boolValue
    }
}
