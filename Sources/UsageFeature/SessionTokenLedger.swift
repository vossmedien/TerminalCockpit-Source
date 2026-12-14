import CoreDomain
import Foundation

/// A session's token use as its CLI recorded it, and the model that answered last.
public struct SessionTokenReport: Equatable, Sendable {
    public let usage: TokenUsage
    public let model: String?
    /// User inputs to the session; nil where only the record's tail was read (Codex).
    public let turns: Int?

    public init(usage: TokenUsage, model: String?, turns: Int? = nil) {
        self.usage = usage
        self.model = model
        self.turns = turns
    }
}

/// Reads token use from the files the CLIs write themselves: Codex's rollout (cumulative
/// `token_count` events) and Claude Code's transcript (usage per assistant message). Nothing
/// is estimated; files are read incrementally, so a long transcript is parsed once.
public actor SessionTokenLedger {
    public static let shared = SessionTokenLedger()

    private struct ClaudeProgress {
        var offset: UInt64 = 0
        var remainder = Data()
        var messages: [String: TokenUsage] = [:]
        var model: String?
        var turns = 0
    }

    private var claude: [URL: ClaudeProgress] = [:]
    private var rollouts: [String: URL] = [:]
    private var codexModels: [String: String] = [:]

    public init() {}

    /// Codex and DeepSeek sessions: the newest cumulative count in the thread's rollout.
    public func codex(threadID: String, codexHome: URL) -> SessionTokenReport? {
        guard let rollout = rolloutURL(threadID: threadID, codexHome: codexHome),
              let tail = Self.tail(of: rollout, bytes: 600_000)
        else { return nil }
        let parsed = Self.parseCodex(tail)
        if let model = parsed.model {
            codexModels[threadID] = model
        }
        guard let usage = parsed.usage else { return nil }
        return SessionTokenReport(usage: usage, model: codexModels[threadID])
    }

    /// Claude sessions: every assistant message counted once, cache reads and writes apart.
    public func claude(transcript: URL) -> SessionTokenReport? {
        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? handle.close() }
        var progress = claude[transcript] ?? ClaudeProgress()
        let size = (try? handle.seekToEnd()) ?? 0
        if size < progress.offset {
            progress = ClaudeProgress()
        }
        try? handle.seek(toOffset: progress.offset)
        let data = progress.remainder + ((try? handle.readToEnd()) ?? Data())
        let complete = data.lastIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.startIndex
        progress.turns += Self.parseClaude(
            data[data.startIndex ..< complete], into: &progress.messages, model: &progress.model,
        )
        progress.remainder = Data(data[complete...])
        progress.offset = size
        claude[transcript] = progress
        let usage = progress.messages.values.reduce(TokenUsage.zero, +)
        return usage.isEmpty ? nil : SessionTokenReport(usage: usage, model: progress.model, turns: progress.turns)
    }

    /// Turns over the whole rollout, for a worker's cost when it reports; the periodic
    /// usage read stays on the tail. Streams in chunks, so a large rollout is not held in memory.
    public func codexTurns(threadID: String, codexHome: URL) -> Int? {
        guard let rollout = rolloutURL(threadID: threadID, codexHome: codexHome),
              let handle = try? FileHandle(forReadingFrom: rollout)
        else { return nil }
        defer { try? handle.close() }
        var turns = 0
        var remainder = Data()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            let data = remainder + chunk
            let complete = data.lastIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.startIndex
            turns += Self.countCodexTurns(data[data.startIndex ..< complete])
            remainder = Data(data[complete...])
        }
        return turns + Self.countCodexTurns(remainder)
    }

    /// Each turn starts with one `task_started` event; newer Codex versions no longer write
    /// `user_message` events, so those cannot count turns.
    static func countCodexTurns(_ data: Data) -> Int {
        let marker = Data(#""type":"task_started""#.utf8)
        return data.split(separator: UInt8(ascii: "\n")).count(where: { $0.range(of: marker) != nil })
    }

    private func rolloutURL(threadID: String, codexHome: URL) -> URL? {
        if let known = rollouts[threadID], FileManager.default.fileExists(atPath: known.path) {
            return known
        }
        rollouts[threadID] = Self.findRollout(threadID: threadID, codexHome: codexHome)
        return rollouts[threadID]
    }

    /// Codex names each rollout `rollout-<time>-<thread>.jsonl` below `sessions` or `archived_sessions`.
    static func findRollout(threadID: String, codexHome: URL) -> URL? {
        for folder in ["sessions", "archived_sessions"] {
            let root = codexHome.appendingPathComponent(folder, isDirectory: true)
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                if file.lastPathComponent.hasSuffix("-\(threadID).jsonl") {
                    return file
                }
            }
        }
        return nil
    }

    static func tail(of url: URL, bytes: UInt64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
        return try? handle.readToEnd()
    }

    /// The last `total_token_usage` and the last `turn_context` model. Codex counts cached
    /// input inside `input_tokens`.
    static func parseCodex(_ data: Data) -> (usage: TokenUsage?, model: String?) {
        var usage: TokenUsage?
        var model: String?
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = object["payload"] as? [String: Any]
            else { continue }
            if object["type"] as? String == "turn_context", let name = payload["model"] as? String {
                model = name
            }
            guard payload["type"] as? String == "token_count",
                  let total = (payload["info"] as? [String: Any])?["total_token_usage"] as? [String: Any]
            else { continue }
            let input = total["input_tokens"] as? Int ?? 0
            let cached = total["cached_input_tokens"] as? Int ?? 0
            usage = TokenUsage(
                input: input - cached, cachedInput: cached, cacheWrite: total["cache_write_input_tokens"] as? Int ?? 0,
                output: total["output_tokens"] as? Int ?? 0,
            )
        }
        return (usage, model)
    }

    /// Claude writes one line per content block, each repeating its message's usage; the last
    /// line of a message wins. Returns the user inputs (text prompts, not tool results) in `data`.
    @discardableResult
    static func parseClaude(
        _ data: Data, into messages: inout [String: TokenUsage], model: inout String?,
    ) -> Int {
        var turns = 0
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if object["type"] as? String == "user", (object["message"] as? [String: Any])?["content"] is String {
                turns += 1
                continue
            }
            guard object["type"] as? String == "assistant",
                  let message = object["message"] as? [String: Any],
                  let id = message["id"] as? String, let usage = message["usage"] as? [String: Any]
            else { continue }
            if let name = message["model"] as? String, !name.hasPrefix("<") {
                model = name
            }
            messages[id] = TokenUsage(
                input: usage["input_tokens"] as? Int ?? 0, cachedInput: usage["cache_read_input_tokens"] as? Int ?? 0,
                cacheWrite: usage["cache_creation_input_tokens"] as? Int ?? 0,
                output: usage["output_tokens"] as? Int ?? 0,
            )
        }
        return turns
    }
}
