import Diagnostics
import Foundation

/// Whether a project lead, or a subagent of it, changed files or ran commands: a lead coordinates and
/// delegates, and it and its own subagents only read (ADR 0037). The vsmBooking lead gave two tasks to
/// `general-purpose` subagents, which wrote files and ran 216 shell commands, one in another repository,
/// and issued a TLS certificate itself with `acme.sh` (13.10.2026). Called off the main thread; each
/// subagent's transcript is read once from `window` before its end, the lead's from its end, then only what
/// was appended.
public final class ClaudeSubagentWrites: @unchecked Sendable {
    public static let shared = ClaudeSubagentWrites()

    public struct Write: Equatable, Sendable {
        /// The native tool call, for one notice per call.
        public let toolUseID: String
        public let tool: String
        /// The command or file, shortened.
        public let target: String
        /// A successful native result confirms the call; a denial or error confirms only an attempt.
        public let succeeded: Bool

        public init(toolUseID: String, tool: String, target: String, succeeded: Bool = true) {
            self.toolUseID = toolUseID
            self.tool = tool
            self.target = target
            self.succeeded = succeeded
        }
    }

    /// Who wrote the transcript: a shell is evidence by who runs it.
    public enum Writer: Sendable {
        /// A subagent: its type (`.meta.json`) says whether it reads with a shell (`Explore`, `Plan`).
        case subagent
        /// The lead itself: any command off the reading list (`ClaudeLeadPermissions`).
        case lead
    }

    private struct Entry {
        var offset: UInt64?
        var agentType: String?
        var pending: [String: Write] = [:]
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    static let fileTools = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    static let readingTypes: Set = ["Explore", "Plan"]
    static let window: UInt64 = 1 << 20
    /// Commands a lead read with before its lockdown, which the notice leaves alone; its launch does
    /// not approve them (`ClaudeLeadPermissions.readingCommands`).
    static let inspecting = [
        "cd", "cat", "head", "tail", "wc", "grep", "rg", "echo", "sleep", "date", "jq", "sort", "uniq", "which",
    ]

    public init() {}

    /// The calls by which the transcript changed something since the last read.
    public func writes(transcript: URL, by writer: Writer) -> [Write] {
        lock.withLock {
            var entry = entries[transcript.path] ?? Entry()
            if writer == .subagent, entry.agentType == nil {
                entry.agentType = Self.agentType(of: transcript)
            }
            defer {
                // Transcripts of closed sessions linger otherwise; a few hundred keys stay small.
                if entries.count > 256 {
                    entries.removeAll()
                }
                entries[transcript.path] = entry
            }
            // The lead's own history before the Cockpit looked is past; a subagent's is its current work.
            let previousOffset = entry.offset
            let lines = Self.appendedLines(
                transcript, offset: &entry.offset, window: writer == .lead ? 0 : Self.window,
            )
            if let previousOffset, let offset = entry.offset, offset < previousOffset {
                entry.pending.removeAll()
            }
            return lines.flatMap { Self.observe($0, by: writer, entry: &entry) }
        }
    }

    /// Whole lines after `offset`; the first read starts `window` before the end, at a line start.
    private static func appendedLines(_ url: URL, offset: inout UInt64?, window: UInt64) -> [Substring] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        if let known = offset, known > size {
            offset = nil // replaced or cut: read it as new
        }
        let firstRead = offset == nil
        let start = offset ?? (size > window ? size - window : 0)
        offset = offset ?? start
        guard size > start, (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd(),
              let end = data.lastIndex(of: UInt8(ascii: "\n"))
        else { return [] }
        // A line still being written is read next time.
        let whole = data[data.startIndex ... end]
        offset = start + UInt64(whole.count)
        var lines = (String(bytes: whole, encoding: .utf8) ?? "").split(separator: "\n")
        if firstRead, start > 0, !lines.isEmpty {
            lines.removeFirst()
        }
        return lines
    }

    private static func observe(_ line: Substring, by writer: Writer, entry: inout Entry) -> [Write] {
        guard line.contains(#""tool_use""#) || line.contains(#""tool_result""#),
              let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]]
        else { return [] }
        var found: [Write] = []
        for block in blocks {
            if record["type"] as? String == "assistant", block["type"] as? String == "tool_use",
               let call = write(block, by: writer, agentType: entry.agentType) {
                entry.pending[call.toolUseID] = call
            } else if record["type"] as? String == "user", block["type"] as? String == "tool_result",
                      let id = block["tool_use_id"] as? String,
                      let call = entry.pending.removeValue(forKey: id) {
                found.append(Write(
                    toolUseID: id, tool: call.tool, target: call.target,
                    succeeded: ClaudeQuestionResults.succeeds(block["is_error"]),
                ))
            }
        }
        return found
    }

    private static func write(_ block: [String: Any], by writer: Writer, agentType: String?) -> Write? {
        guard let name = block["name"] as? String, let id = block["id"] as? String else { return nil }
        let input = block["input"] as? [String: Any] ?? [:]
        if fileTools.contains(name) {
            return Write(toolUseID: id, tool: name, target: brief(input["file_path"]))
        }
        if name == "Bash", let command = input["command"] as? String,
           sideEffect(command, by: writer, agentType: agentType) {
            return Write(toolUseID: id, tool: name, target: brief(command))
        }
        return nil
    }

    /// A subagent's shell counts unless its type reads with one or is not known yet; the lead's counts
    /// unless every part of the command is on the reading list and nothing is redirected to a file.
    static func sideEffect(_ command: String, by writer: Writer, agentType: String?) -> Bool {
        switch writer {
        case .subagent:
            return agentType.map { !readingTypes.contains($0) } ?? false
        case .lead:
            let plain = ["2>&1", "2>/dev/null", ">/dev/null"].reduce(command) {
                $0.replacingOccurrences(of: $1, with: "")
            }
            let parts = plain.components(separatedBy: CharacterSet(charactersIn: "&|;\n"))
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let reading = ClaudeLeadPermissions.readingCommands + inspecting
            return plain.contains(">") || parts.contains { part in
                !ClaudeLeadPermissions.exactReadingCommands.contains(part)
                    && !reading.contains { part == $0 || part.hasPrefix($0 + " ") }
            }
        }
    }

    private static func brief(_ value: Any?) -> String {
        let safe = SensitiveValueRedactor().redactSecrets(value as? String ?? "")
        let text = safe.split(separator: "\n").first.map(String.init) ?? ""
        return String(text.prefix(120))
    }

    private static func agentType(of transcript: URL) -> String? {
        let meta = transcript.deletingPathExtension().appendingPathExtension("meta.json")
        guard let data = try? Data(contentsOf: meta),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["agentType"] as? String
    }
}
