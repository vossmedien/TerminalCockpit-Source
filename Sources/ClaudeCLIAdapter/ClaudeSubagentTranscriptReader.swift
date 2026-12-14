import Foundation

/// Reads a Claude subagent's own transcript (`subagents/agent-<id>.jsonl`), and the output a
/// background shell or monitor wrote, for the Cockpit's viewer. Called off the main thread.
public enum ClaudeSubagentTranscriptReader {
    /// The agent's task and its newest steps; `nil` when the transcript cannot be read. A long
    /// transcript is read from `window` before its end, with the task from its first line; later
    /// calls read only what was appended. A screenshot or file an agent read fills a line of a few
    /// hundred kilobytes, so a small tail held only a handful of steps and never the task.
    public static func steps(_ url: URL, window: Int = 8 << 20, limit: Int = 400) -> [ClaudeSubagentStep]? {
        ClaudeSubagentTranscripts.shared.steps(url, window: window, limit: limit)
    }

    /// The last `bytes` of a shell's or monitor's output; `nil` when there is none.
    public static func outputTail(_ url: URL, bytes: Int = 16384) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        return text(data)
    }

    static func parse(_ records: [[String: Any]]) -> [ClaudeSubagentStep] {
        var steps = ClaudeSubagentSteps()
        records.forEach { steps.add($0) }
        return steps.visible
    }

    /// `Bash · swift build`, `Read · /path/File.swift`: the tool and its most telling argument.
    static func summary(of block: [String: Any]) -> String {
        let name = block["name"] as? String ?? "Tool"
        let input = block["input"] as? [String: Any] ?? [:]
        let keys = ["command", "file_path", "path", "pattern", "url", "query", "description", "prompt"]
        guard let value = keys.lazy.compactMap({ input[$0] as? String }).first else { return name }
        let line = value.split(separator: "\n").first.map(String.init) ?? value
        return name + " · " + String(line.prefix(200))
    }

    /// Text of a file's tail, which may start in the middle of a character.
    static func text(_ data: Data) -> String {
        let whole = data.drop { $0 & 0xC0 == 0x80 }
        return String(bytes: whole, encoding: .utf8) ?? String(bytes: whole, encoding: .isoLatin1) ?? ""
    }
}

/// The subagent transcripts the viewer shows, each followed from where its last read stopped.
final class ClaudeSubagentTranscripts: @unchecked Sendable {
    static let shared = ClaudeSubagentTranscripts()

    private struct Entry {
        let file: ClaudeFileStatus
        var offset: UInt64 = 0
        var steps = ClaudeSubagentSteps()
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func steps(_ url: URL, window: Int, limit: Int) -> [ClaudeSubagentStep]? {
        lock.withLock {
            guard let status = ClaudeFileStatus(url), let handle = try? FileHandle(forReadingFrom: url) else {
                entries[url.path] = nil
                return nil
            }
            defer { try? handle.close() }
            var entry = entries[url.path]
                .flatMap { $0.file.isSameFile(as: status) && $0.offset <= status.size ? $0 : nil }
                ?? Self.start(handle, file: status, window: window)
            read(handle, into: &entry, size: status.size, window: window)
            entry.steps.trim(to: limit)
            if entries[url.path] == nil, entries.count >= 8 {
                entries.removeAll()
            }
            entries[url.path] = entry
            return entry.steps.visible
        }
    }

    /// A transcript longer than `window` starts with the task from its first line.
    private static func start(_ handle: FileHandle, file: ClaudeFileStatus, window: Int) -> Entry {
        var entry = Entry(file: file)
        guard file.size > UInt64(window), (try? handle.seek(toOffset: 0)) != nil,
              let head = try? handle.read(upToCount: 1 << 20), let end = head.firstIndex(of: 0x0A),
              let record = try? JSONSerialization.jsonObject(with: head[..<end]) as? [String: Any]
        else { return entry }
        entry.steps.add(record)
        return entry
    }

    /// Parses the complete lines from the entry's offset, at most the last `window` bytes of them.
    private func read(_ handle: FileHandle, into entry: inout Entry, size: UInt64, window: Int) {
        let from = max(entry.offset, size > UInt64(window) ? size - UInt64(window) : 0)
        guard size > from, (try? handle.seek(toOffset: from)) != nil,
              let data = try? handle.read(upToCount: Int(size - from)), let end = data.lastIndex(of: 0x0A)
        else { return }
        var lines = data[..<end].split(separator: 0x0A, omittingEmptySubsequences: false)
        if from > entry.offset, !lines.isEmpty {
            // Started in the middle of a line.
            lines.removeFirst()
        }
        for line in lines {
            if let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
                entry.steps.add(record)
            }
        }
        entry.offset = from + UInt64(end - data.startIndex + 1)
    }
}
