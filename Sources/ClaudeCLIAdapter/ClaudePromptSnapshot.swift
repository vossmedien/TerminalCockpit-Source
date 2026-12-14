import Foundation

/// Claude Code 2.1.285 records a conversation's rendered system prompt with its first request (a
/// `prompt_snapshot` attachment in the transcript) and sends that record on every later request and
/// resume, "even when a later launch passes different text, until the conversation is compacted"
/// (`--system-prompt-snapshot`). A tile resumed with changed Cockpit instructions kept the old ones: a
/// German standing instruction reached no resumed conversation, and did with the option off (probed
/// 30.09.2026). A record is renewed after compaction.
///
/// The price of `off`, which Claude documents for iterating on prompt text: it never records, so the
/// stale record stays the newest and every later launch of the conversation needs `off` again, until
/// its next compaction (rare with a 1M context). Until then the prompt is rendered fresh on every
/// request: whenever a rendered part changes, such as the memory index or the environment, the next
/// request re-reads the whole conversation without the prompt cache.
public enum ClaudePromptSnapshot {
    public enum State: Equatable, Sendable {
        /// No record in force: a new conversation, one compacted since its record, an older CLI or an
        /// unreadable transcript. The next request records the prompt of this launch.
        case none
        /// The record in force holds exactly the appended prompt of this launch.
        case current
        /// The record in force holds another appended prompt (an older, a longer or a shorter one) or
        /// none; only a freshly rendered prompt carries this launch's.
        case stale
    }

    /// The newest record lay within the last 32 MB of 200 MB transcripts (30.09.2026).
    static let byteBudget = 96 << 20
    static let window = 1 << 20
    /// Records take well under a megabyte; longer lines are tool output and are skipped unread.
    static let longestRecord = 16 << 20
    private static let markers = [Data("\"prompt_snapshot\"".utf8), Data("\"compact_boundary\"".utf8)]
    private static let newline = UInt8(ascii: "\n")

    /// Claude records `--append-system-prompt` as one element of the prompt, character for character
    /// (checked on Cockpit tiles, 30.09.2026). Only an equal element counts: a record with a longer text,
    /// e.g. the standing instruction before the user emptied or shortened it, merely contains this
    /// launch's and would keep the old instruction in force.
    public static func state(of appended: String, transcript: URL) -> State {
        guard let prompt = recordInForce(in: transcript, byteBudget: byteBudget) else { return .none }
        return prompt.contains(appended) ? .current : .stale
    }

    /// The prompt of the newest record, read backwards; nil when a compaction came after it or none
    /// is found.
    static func recordInForce(
        in url: URL, byteBudget: Int, window: Int = window, longestRecord: Int = longestRecord,
    ) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard var position = try? handle.seekToEnd() else { return nil }
        var reader = BackwardLines(longestRecord: longestRecord)
        var scanned = 0
        while position > 0, scanned < byteBudget {
            let count = Int(min(UInt64(window), position))
            position -= UInt64(count)
            guard (try? handle.seek(toOffset: position)) != nil,
                  let chunk = try? handle.read(upToCount: count), chunk.count == count else { return nil }
            scanned += count
            guard let complete = reader.completeLines(before: chunk, atStart: position == 0),
                  markers.contains(where: { complete.range(of: $0) != nil }) else { continue }
            for line in complete.split(separator: newline).reversed() {
                switch record(in: Data(line)) {
                case let .snapshot(prompt): return prompt
                case .compaction: return nil
                case nil: continue
                }
            }
        }
        return nil
    }

    /// Joins windows read from the end into complete lines.
    struct BackwardLines {
        let longestRecord: Int
        /// The start of the line whose rest came in the later windows.
        private var partial = Data()
        /// Inside a line longer than any record: its bytes are dropped up to its start.
        private var skipping = false

        init(longestRecord: Int) {
            self.longestRecord = longestRecord
        }

        /// The complete lines ending in `chunk` or in the partial line after it; nil inside a long line.
        mutating func completeLines(before chunk: Data, atStart: Bool) -> Data? {
            var buffer = chunk
            if skipping {
                guard let last = buffer.lastIndex(of: newline) else { return nil }
                buffer = Data(buffer[...last])
                skipping = false
            } else {
                buffer.append(partial)
            }
            partial = Data()
            guard !atStart else { return buffer }
            guard let first = buffer.firstIndex(of: newline) else {
                if buffer.count > longestRecord {
                    skipping = true
                } else {
                    partial = buffer
                }
                return nil
            }
            partial = Data(buffer[..<first])
            return Data(buffer[(first + 1)...])
        }
    }

    private enum Record {
        case snapshot([String])
        case compaction
    }

    /// Mentions of either word in messages or tool output are no record.
    private static func record(in line: Data) -> Record? {
        guard markers.contains(where: { line.range(of: $0) != nil }),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return nil }
        if object["type"] as? String == "system", object["subtype"] as? String == "compact_boundary" {
            return .compaction
        }
        guard let attachment = object["attachment"] as? [String: Any],
              attachment["type"] as? String == "prompt_snapshot",
              let prompt = attachment["systemPrompt"] as? [String]
        else { return nil }
        return .snapshot(prompt)
    }
}
