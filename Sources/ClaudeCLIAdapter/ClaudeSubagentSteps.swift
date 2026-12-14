import Foundation

/// One readable step of a Claude subagent's work, newest last.
public struct ClaudeSubagentStep: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// What the parent session asked of the agent.
        case task
        /// Something the agent said; `endsTurn` for its answer.
        case text
        /// A tool call with its result, while it has one.
        case tool
    }

    public let id: String
    public let kind: Kind
    public var text: String
    /// A tool's result, shortened.
    public var detail: String?
    public var date: Date?
    public var isRunning = false
    public var isError = false
    public var endsTurn = false
}

/// The steps of one subagent transcript, built record by record, so records appended later extend
/// them without reading the earlier ones again.
struct ClaudeSubagentSteps {
    private(set) var all: [ClaudeSubagentStep] = []
    /// The step of each tool call by the call's id, for the result that follows it.
    private var tools: [String: String] = [:]

    /// The steps with something to show.
    var visible: [ClaudeSubagentStep] {
        all.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    mutating func add(_ record: [String: Any]) {
        // Claude Code stores hook activation, stop-hook feedback and cross-session reminders as
        // meta user records. They are bookkeeping, not something the user or the agent said, and
        // a goal loop would otherwise bury the conversation under repeated feedback blocks.
        guard record["isMeta"] as? Bool != true else { return }
        let message = record["message"] as? [String: Any]
        let date = ClaudeBackgroundTaskTracker.date(record["timestamp"] as? String)
        let id = record["uuid"] as? String ?? "\(all.count)"
        let kind: ClaudeSubagentStep.Kind = record["type"] as? String == "user" ? .task : .text
        if let text = message?["content"] as? String {
            all.append(.init(id: id, kind: kind, text: text, date: date))
            return
        }
        let endsTurn = message?["stop_reason"] as? String == "end_turn"
        for (index, block) in (message?["content"] as? [[String: Any]] ?? []).enumerated() {
            let step = ClaudeSubagentStep(id: "\(id)-\(index)", kind: kind, text: "", date: date, endsTurn: endsTurn)
            add(block, as: step)
        }
    }

    /// Keeps the agent's task and the newest `limit` steps after it.
    mutating func trim(to limit: Int) {
        guard all.count > limit + 1 else { return }
        let task = all.first.flatMap { $0.kind == .task ? $0 : nil }
        all = (task.map { [$0] } ?? []) + all.suffix(limit)
        let kept = Set(all.map(\.id))
        tools = tools.filter { kept.contains($0.value) }
    }

    private mutating func add(_ block: [String: Any], as step: ClaudeSubagentStep) {
        switch block["type"] as? String {
        case "text":
            var step = step
            step.text = block["text"] as? String ?? ""
            all.append(step)
        case "tool_use":
            tools[block["id"] as? String ?? step.id] = step.id
            let text = ClaudeSubagentTranscriptReader.summary(of: block)
            all.append(.init(id: step.id, kind: .tool, text: text, date: step.date, isRunning: true))
        case "tool_result":
            guard let call = (block["tool_use_id"] as? String).flatMap({ tools[$0] }),
                  let index = all.lastIndex(where: { $0.id == call })
            else { return }
            let result = ClaudeBackgroundTaskTracker.text(of: ["message": ["content": [block]]])
            all[index].isRunning = false
            all[index].isError = block["is_error"] as? Bool == true
            all[index].detail = String(result.prefix(4000))
        default:
            return
        }
    }
}
