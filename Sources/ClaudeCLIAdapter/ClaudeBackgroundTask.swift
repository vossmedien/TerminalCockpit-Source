import Foundation

/// One piece of background work of a Claude session: a shell, a monitor, a subagent or a
/// workflow run of subagents.
public struct ClaudeBackgroundTask: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case shell
        case monitor
        case agent
        case workflow
    }

    public enum State: String, Sendable {
        case running
        case completed
        case failed
        case stopped
        case expired
    }

    public let id: String
    public var kind: Kind
    public var label: String?
    public var startedAt: Date?
    public var state = State.running
    public var endedAt: Date?
    /// The last event or notice text, e.g. a monitor's matched line.
    public var lastEvent: String?
    public var lastEventAt: Date?
    /// The workflow run an agent belongs to.
    public var parentID: String?
    /// The agent's own transcript.
    public var transcript: URL?
    /// Where a shell or monitor writes its output.
    public var output: URL?
    /// The agent's type, or its phase in a workflow run.
    public var role: String?
    public var model: String?
    /// The command a shell or monitor runs, as Claude's tool call gave it (at most 2,000 bytes kept).
    public var command: String?
    /// A workflow run's folder with its journal and agent transcripts.
    var runDirectory: URL?

    public var isRunning: Bool {
        state == .running
    }
}

/// One `<task-notification>` Claude sends itself: the tasks it names and how they ended, if they
/// did. A monitor's expiry and a stop for too much output are events without a status.
struct ClaudeTaskNotice {
    let ids: [String]
    let status: String?
    let summary: String?
    let event: String?
    /// A subagent reported but left work of its own running; it resumes later.
    let keepsAgentRunning: Bool

    init(_ block: String) {
        // Resume notices list markers like `__orphan_summary__:shell` among the ids.
        ids = Self.values("task-id", in: block).filter { !$0.hasPrefix("__orphan_summary") }
        status = Self.values("status", in: block).first
        summary = Self.values("summary", in: block).first
        event = Self.values("event", in: block).first?.trimmingCharacters(in: .whitespacesAndNewlines)
        keepsAgentRunning = block.contains("background work of its own still running")
    }

    /// Every notice in a user message, a queued command or a queue record that is one; a text
    /// merely quoting a notice is none.
    static func all(in text: String) -> [Self] {
        guard text.drop(while: \.isWhitespace).hasPrefix("<task-notification>") else { return [] }
        return text.components(separatedBy: "<task-notification>").dropFirst().map(Self.init)
    }

    var endState: ClaudeBackgroundTask.State? {
        if let state = Self.state(of: status) {
            return state
        }
        if event?.hasPrefix("[Monitor expired") == true {
            return .expired
        }
        return event?.hasPrefix("[Monitor stopped") == true ? .stopped : nil
    }

    /// After `--resume` Claude restarts recent background agents by itself.
    var restartsAgent: Bool {
        summary?.contains("was restarted after the previous session ended") == true
    }

    /// The description quoted in the summary: `Agent "…" finished`, `Background command "…" completed`.
    /// A command may quote text itself (`until grep -q "EXIT=" …`); it ends at the quote before the outcome.
    var quotedName: String? {
        guard let summary, let open = summary.firstIndex(of: "\"") else { return nil }
        let rest = summary[summary.index(after: open)...]
        let outcome = Self.outcomes.compactMap { rest.range(of: "\" " + $0, options: .backwards) }
            .max { $0.lowerBound < $1.lowerBound }
        return (outcome?.lowerBound ?? rest.firstIndex(of: "\"")).map { String(rest[..<$0]) }
    }

    private static let outcomes = [
        "completed", "failed", "finished", "was ", "is ", "stopped", "ended", "stream ", "script ", "(",
    ]

    /// What a status or `task_status` value says about the end of a task; `nil` while it runs.
    static func state(of status: String?) -> ClaudeBackgroundTask.State? {
        switch status {
        case "completed": .completed
        case "failed": .failed
        case "stopped", "killed": .stopped
        default: nil
        }
    }

    static func values(_ tag: String, in text: String) -> [String] {
        text.components(separatedBy: "<\(tag)>").dropFirst().compactMap { part in
            part.range(of: "</\(tag)>").map { String(part[..<$0.lowerBound]) }
        }
    }
}

extension ClaudeBackgroundTaskTracker {
    /// The text of a user record: a message, text blocks and tool results, also ones given as lists.
    static func text(of record: [String: Any]) -> String {
        let content = (record["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            return text
        }
        return (content as? [[String: Any]] ?? []).map { block in
            if let text = block["text"] as? String ?? block["content"] as? String {
                return text
            }
            let parts = block["content"] as? [[String: Any]] ?? []
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    /// The notices of a user record: its message or text blocks that are one. A tool's output
    /// quoting a notice (a `Read` of a transcript) must not end or restart the session's tasks.
    static func noticeText(of record: [String: Any]) -> String {
        let content = (record["message"] as? [String: Any])?["content"]
        let texts = (content as? String).map { [$0] } ?? (content as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        return texts.filter { !ClaudeTaskNotice.all(in: $0).isEmpty }.joined(separator: "\n")
    }

    static func toolUseID(of record: [String: Any]) -> String? {
        let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        return blocks.lazy.compactMap { $0["tool_use_id"] as? String }.first
    }

    /// "Output is being written to: /private/tmp/claude-501/…/tasks/b1.output"
    static func outputPath(in text: String) -> URL? {
        guard let start = text.range(of: "Output is being written to: "),
              let end = text.range(of: ".output", range: start.upperBound ..< text.endIndex)
        else { return nil }
        return URL(fileURLWithPath: String(text[start.upperBound ..< end.upperBound]))
    }

    /// "Monitor started (task bo312cihg, expires in 30m …)" as the whole result, not quoted in one.
    static func startedMonitor(in text: String) -> String? {
        let prefix = "Monitor started (task "
        guard text.hasPrefix(prefix) else { return nil }
        let id = text.dropFirst(prefix.count).prefix { $0.isLetter || $0.isNumber }
        return id.isEmpty ? nil : String(id)
    }

    static func kind(of taskType: String?) -> Kind {
        guard let taskType else { return .shell }
        if taskType.contains("agent") {
            return .agent
        }
        if taskType.contains("workflow") {
            return .workflow
        }
        return taskType.contains("monitor") ? .monitor : .shell
    }

    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}
