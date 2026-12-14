import Foundation

/// Background shells, monitors, subagents and workflow runs Claude started, followed through its
/// transcript records until their end: a notice with a status, a monitor's expiry, a `TaskStop`.
/// Claude also counts them in its footer ("1 shell still running"). A process restart ends them
/// without a notice, so the caller compares each start with the process start.
struct ClaudeBackgroundTaskTracker {
    typealias Kind = ClaudeBackgroundTask.Kind
    typealias State = ClaudeBackgroundTask.State

    private(set) var tasks: [String: ClaudeBackgroundTask] = [:]
    /// Descriptions of recent tool calls by id, for the task each one starts, oldest first.
    private var labels: [String: String] = [:]
    /// The full commands of the same tool calls, for telling waiting loops from work.
    private var commands: [String: String] = [:]
    private var labelOrder: [String] = []
    /// How tasks this transcript never started ended, for work a `/clear` carried over into it.
    private var foreignEnds: [String: (state: State, date: Date?)] = [:]
    /// Tasks taken over from the conversation before a `/clear`; each only once.
    private var adopted: Set<String> = []
    /// The session's own folder next to its transcript, where subagent transcripts live.
    let sessionDirectory: URL?
    /// Where the session's `.output` files are, learned from the first one named.
    private var outputDirectory: URL?

    init(sessionDirectory: URL? = nil) {
        self.sessionDirectory = sessionDirectory
    }

    mutating func observe(_ record: [String: Any]) {
        guard record["isSidechain"] as? Bool != true else { return }
        let date = Self.date(record["timestamp"] as? String)
        switch record["type"] as? String {
        case "assistant":
            noteLabels(record)
        case "user":
            let text = Self.text(of: record)
            if let result = record["toolUseResult"] as? [String: Any] {
                observeResult(result, toolUseID: Self.toolUseID(of: record), text: text, date: date)
            }
            observeNotices(in: Self.noticeText(of: record), date: date)
        case "queue-operation":
            // Queued notices, also ones a later `remove` takes out before they reach the conversation.
            observeNotices(in: record["content"] as? String ?? "", date: date)
        case "attachment":
            observeAttachment(record["attachment"] as? [String: Any] ?? [:], date: date)
        default:
            break
        }
    }

    /// Ends a running task and every agent of it, if it is a workflow run.
    mutating func close(_ id: String, as state: State, date: Date?) {
        guard tasks[id]?.isRunning == true else { return }
        tasks[id]?.state = state
        tasks[id]?.endedAt = date
        for child in tasks.values where child.parentID == id && child.isRunning {
            close(child.id, as: state, date: date)
        }
    }

    mutating func update(_ id: String, _ change: (inout ClaudeBackgroundTask) -> Void) {
        guard var task = tasks[id] else { return }
        change(&task)
        tasks[id] = task
    }

    /// An agent a workflow run started, read from the run's journal.
    mutating func startAgent(_ id: String, of run: String, label: String?, phase: String?, transcript: URL, at: Date) {
        guard tasks[id] == nil else { return }
        var agent = ClaudeBackgroundTask(id: id, kind: .agent, label: label, startedAt: at)
        agent.parentID = run
        agent.role = phase
        agent.transcript = transcript
        tasks[id] = agent
    }

    /// A task of the conversation before a `/clear`: it runs on in the same process and reports into
    /// this transcript, maybe before it is taken over.
    mutating func adopt(_ task: ClaudeBackgroundTask) {
        guard tasks[task.id] == nil, adopted.insert(task.id).inserted else { return }
        tasks[task.id] = task
        if let end = foreignEnds[task.id] {
            close(task.id, as: end.state, date: end.date)
        }
    }

    /// What the Claude process started at `processStart` runs, and what of it ended within `retention`.
    func current(since processStart: Date, now: Date, retention: TimeInterval) -> [ClaudeBackgroundTask] {
        tasks.values.filter { Self.isCurrent($0, since: processStart, now: now, retention: retention) }
            .sorted { ($0.startedAt ?? .distantPast, $0.id) < ($1.startedAt ?? .distantPast, $1.id) }
    }

    /// Forgets work of earlier processes and ends older than `retention`.
    mutating func prune(before processStart: Date, now: Date, retention: TimeInterval) {
        tasks = tasks.filter { Self.isCurrent($0.value, since: processStart, now: now, retention: retention) }
    }

    private static func isCurrent(
        _ task: ClaudeBackgroundTask, since processStart: Date, now: Date, retention: TimeInterval,
    ) -> Bool {
        (task.startedAt ?? .distantPast) >= processStart
            && (task.isRunning || (task.endedAt ?? .distantPast) > now.addingTimeInterval(-retention))
    }

    private mutating func observeResult(_ result: [String: Any], toolUseID: String?, text: String, date: Date?) {
        let label = toolUseID.flatMap { labels.removeValue(forKey: $0) }
        let command = toolUseID.flatMap { commands.removeValue(forKey: $0) }
        if let id = result["backgroundTaskId"] as? String {
            open(id, kind: .shell, label: label, date: date, output: Self.outputPath(in: text))
            tasks[id]?.command = command
        } else if let id = result["taskId"] as? String, result["timeoutMs"] is NSNumber {
            // Persistent monitors (`timeoutMs` 0) too: they run until a stop or the process ends.
            open(id, kind: .monitor, label: label, date: date)
            tasks[id]?.command = command
        } else if let id = Self.startedMonitor(in: text) {
            // Claude versions whose result carried the text only.
            open(id, kind: .monitor, label: label, date: date)
            tasks[id]?.command = command
        } else if let id = result["resumedAgentId"] as? String {
            // A finished agent continued with SendMessage runs again until its next notice.
            reopen(id, date: date, label: nil)
        } else if let id = result["task_id"] as? String,
                  (result["message"] as? String)?.hasPrefix("Successfully stopped") == true {
            // `TaskStop` on the session's own task sends no notice.
            close(id, as: .stopped, date: date)
        } else {
            launch(result, label: label, date: date)
        }
    }

    private mutating func launch(_ result: [String: Any], label: String?, date: Date?) {
        let status = result["status"] as? String
        guard status == "async_launched" || (status == "forked" && result["background"] as? Bool == true)
        else { return }
        if result["taskType"] as? String == "local_workflow", let id = result["taskId"] as? String {
            open(id, kind: .workflow, label: result["workflowName"] as? String ?? label, date: date)
            tasks[id]?.runDirectory = (result["transcriptDir"] as? String).map { URL(fileURLWithPath: $0) }
        } else if let id = result["agentId"] as? String {
            let name = result["description"] as? String ?? result["commandName"] as? String
            open(id, kind: .agent, label: name ?? label, date: date)
            tasks[id]?.model = result["resolvedModel"] as? String
        }
    }

    private mutating func open(_ id: String, kind: Kind, label: String?, date: Date?, output: URL? = nil) {
        if let output {
            outputDirectory = output.deletingLastPathComponent()
        }
        var task = ClaudeBackgroundTask(id: id, kind: kind, label: label ?? tasks[id]?.label, startedAt: date)
        if kind == .agent {
            task.transcript = sessionDirectory?.appending(path: "subagents/agent-\(id).jsonl")
        } else if kind != .workflow {
            task.output = output ?? outputDirectory?.appending(path: "\(id).output")
        }
        tasks[id] = task
    }

    private mutating func reopen(_ id: String, date: Date?, label: String?) {
        guard tasks[id] != nil else { return open(id, kind: .agent, label: label, date: date) }
        update(id) { task in
            task.state = .running
            task.endedAt = nil
            task.startedAt = date ?? task.startedAt
        }
    }

    private mutating func observeNotices(in text: String, date: Date?) {
        for notice in ClaudeTaskNotice.all(in: text) {
            for id in notice.ids {
                observe(notice, id: id, date: date)
            }
        }
    }

    private mutating func observe(_ notice: ClaudeTaskNotice, id: String, date: Date?) {
        if let text = notice.event ?? notice.summary {
            tasks[id]?.lastEvent = String(text.prefix(300))
            tasks[id]?.lastEventAt = date
        }
        if notice.restartsAgent {
            reopen(id, date: date, label: notice.quotedName)
        } else if let state = notice.endState, tasks[id] == nil, !notice.keepsAgentRunning {
            if foreignEnds.count >= 256 {
                foreignEnds.removeAll()
            }
            foreignEnds[id] = (state, date)
        } else if let state = notice.endState, !(notice.keepsAgentRunning && tasks[id]?.kind == .agent) {
            close(id, as: state, date: date)
        }
        if tasks[id]?.label == nil {
            tasks[id]?.label = notice.quotedName
        }
    }

    private mutating func observeAttachment(_ attachment: [String: Any], date: Date?) {
        switch attachment["type"] as? String {
        case "queued_command": observeNotices(in: attachment["prompt"] as? String ?? "", date: date)
        case "task_status": observeStatus(attachment, date: date)
        default: break
        }
    }

    /// Claude's own list of its tasks, written e.g. after compacting the conversation.
    private mutating func observeStatus(_ status: [String: Any], date: Date?) {
        guard let id = status["taskId"] as? String else { return }
        guard status["status"] as? String == "running" else {
            if let state = ClaudeTaskNotice.state(of: status["status"] as? String) {
                close(id, as: state, date: date)
            }
            return
        }
        if tasks[id] == nil {
            let output = (status["outputFilePath"] as? String).map { URL(fileURLWithPath: $0) }
            let kind = Self.kind(of: status["taskType"] as? String)
            open(id, kind: kind, label: status["description"] as? String, date: date, output: output)
        }
        if let delta = status["deltaSummary"] as? String {
            tasks[id]?.lastEvent = delta
            tasks[id]?.lastEventAt = date
        }
    }

    private mutating func noteLabels(_ record: [String: Any]) {
        let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        for block in blocks where block["type"] as? String == "tool_use" {
            let input = block["input"] as? [String: Any]
            let full = input?["command"] as? String
            let command = full?.split(separator: "\n").first.map(String.init)
            guard let id = block["id"] as? String, let label = input?["description"] as? String ?? command
            else { continue }
            // Results without a task never take their label; the oldest go first.
            if labelOrder.count >= 256 {
                labelOrder.prefix(64).forEach { labels[$0] = nil; commands[$0] = nil }
                labelOrder.removeFirst(64)
            }
            labels[id] = String(label.prefix(160))
            // Longer commands are no waiting loop anyway; dropping them keeps the tracker small.
            commands[id] = full.flatMap { $0.utf8.count <= 2000 ? $0 : nil }
            labelOrder.append(id)
        }
    }
}
