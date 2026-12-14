import Foundation

/// What the files beside a transcript tell about its running background work: when an agent last
/// wrote and what type it is, which agents a workflow run started and finished, and whether a
/// shell's or monitor's output already ends with its exit. Each file is read only when it changed.
struct ClaudeBackgroundFiles {
    private struct Meta {
        let role: String?
        let label: String?
    }

    private var journalOffsets: [String: UInt64] = [:]
    private var outputDates: [String: Date] = [:]
    private var metas: [String: Meta] = [:]

    mutating func refresh(_ tracker: inout ClaudeBackgroundTaskTracker, now: Date) {
        let running = tracker.tasks.values.filter(\.isRunning).sorted { $0.id < $1.id }
        for task in running {
            switch task.kind {
            case .workflow: followJournal(of: task, in: &tracker, now: now)
            case .agent: noteAgent(task, in: &tracker)
            case .shell, .monitor: checkOutput(of: task, in: &tracker)
            }
        }
        // Agents a journal just named, in the same pass.
        let seen = Set(running.map(\.id))
        for task in tracker.tasks.values where task.isRunning && task.kind == .agent && !seen.contains(task.id) {
            noteAgent(task, in: &tracker)
        }
        metas = metas.filter { tracker.tasks[$0.key] != nil }
        outputDates = outputDates.filter { tracker.tasks[$0.key] != nil }
    }

    private mutating func noteAgent(_ task: ClaudeBackgroundTask, in tracker: inout ClaudeBackgroundTaskTracker) {
        guard let transcript = task.transcript else { return }
        if metas[task.id] == nil {
            metas[task.id] = Self.meta(for: transcript)
        }
        let meta = metas[task.id]
        let modified = ClaudeFileStatus(transcript)?.modifiedAt
        tracker.update(task.id) { task in
            task.role = task.role ?? meta?.role
            task.label = task.label ?? meta?.label
            task.lastEventAt = max(modified ?? .distantPast, task.lastEventAt ?? .distantPast)
        }
    }

    /// `agent-<id>.meta.json`: `{"agentType":"Explore","description":…}`; `nil` until it exists.
    private static func meta(for transcript: URL) -> Meta? {
        let url = transcript.deletingPathExtension().appendingPathExtension("meta.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let type = json["agentType"] as? String
        let role = type == "workflow-subagent" ? json["workflowPhase"] as? String : type
        return Meta(role: role, label: json["description"] as? String)
    }

    /// A run's `journal.jsonl`: `started` names an agent with its label and phase, `result` or
    /// `failed` ends it. A run launched again replays its journal; an agent whose transcript stopped
    /// before this launch was cut off with the earlier one and does not run now.
    private mutating func followJournal(
        of run: ClaudeBackgroundTask, in tracker: inout ClaudeBackgroundTaskTracker, now: Date,
    ) {
        guard let directory = run.runDirectory else { return }
        let journal = directory.appending(path: "journal.jsonl")
        let offset = journalOffsets[run.id] ?? 0
        guard let status = ClaudeFileStatus(journal), status.size > offset,
              let handle = try? FileHandle(forReadingFrom: journal)
        else { return }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd(),
              let end = data.lastIndex(of: 0x0A)
        else { return }
        journalOffsets[run.id] = offset + UInt64(end - data.startIndex + 1)
        for line in data[..<end].split(separator: 0x0A) {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let agent = entry["agentId"] as? String
            else { continue }
            let transcript = directory.appending(path: "agent-\(agent).jsonl")
            let file = ClaudeFileStatus(transcript)
            switch entry["type"] as? String {
            case "started":
                if let file, let launch = run.startedAt, file.modifiedAt < launch.addingTimeInterval(-60) {
                    continue
                }
                tracker.startAgent(
                    agent, of: run.id, label: entry["label"] as? String, phase: entry["phase"] as? String,
                    transcript: transcript, at: file?.createdAt ?? now,
                )
            case "result":
                tracker.close(agent, as: .completed, date: file?.modifiedAt ?? now)
            case "failed":
                tracker.close(agent, as: .failed, date: file?.modifiedAt ?? now)
            default:
                continue
            }
        }
    }

    private mutating func checkOutput(of task: ClaudeBackgroundTask, in tracker: inout ClaudeBackgroundTaskTracker) {
        guard let output = task.output, let status = ClaudeFileStatus(output),
              outputDates[task.id] != status.modifiedAt
        else { return }
        outputDates[task.id] = status.modifiedAt
        if let ending = Self.ending(of: output, size: status.size) {
            tracker.close(task.id, as: ending, date: status.modifiedAt)
        }
    }

    /// Claude closes an output file with `[exited with code N]` or `[killed]`.
    static func ending(of url: URL, size: UInt64) -> ClaudeBackgroundTask.State? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: size > 64 ? size - 64 : 0)) != nil,
              let data = try? handle.read(upToCount: 64),
              let last = ClaudeSubagentTranscriptReader.text(data).split(whereSeparator: \.isNewline).last
        else { return nil }
        let line = last.trimmingCharacters(in: .whitespaces)
        if line == "[killed]" {
            return .stopped
        }
        guard line.hasPrefix("[exited with code "), line.hasSuffix("]") else { return nil }
        return line == "[exited with code 0]" ? .completed : .failed
    }
}
