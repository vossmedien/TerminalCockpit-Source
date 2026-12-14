import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Which records a search reads: all, or a project's (its folders and its open sessions' native IDs).
public struct SessionHistoryScope: Equatable, Sendable {
    /// nil: every record.
    public let folders: [String]?
    public let nativeIDs: Set<String>

    public static let all = Self(folders: nil, nativeIDs: [])

    public init(folders: [String], nativeIDs: Set<String>) {
        self.init(folders: Optional(folders.map(Self.standardized)), nativeIDs: Set(nativeIDs.map { $0.lowercased() }))
    }

    private init(folders: [String]?, nativeIDs: Set<String>) {
        self.folders = folders
        self.nativeIDs = nativeIDs
    }

    func includes(nativeID: String?, workingDirectory: String?) -> Bool {
        guard let folders else { return true }
        if let nativeID, nativeIDs.contains(nativeID.lowercased()) {
            return true
        }
        guard let directory = workingDirectory.map(Self.standardized) else { return false }
        return folders.contains { Self.contains($0, directory) }
    }

    /// Whether `path` lies in `folder`. Text only, no file system access, so the main actor may call it.
    /// No sibling-worktree naming rule (`<folder>-<name>`): a name cannot tell a worktree from a separate
    /// repository (`alpha-Website`), and verifying Git identity per record folder is unbounded work. Records
    /// of other worktrees match through the open sessions' native IDs or the folders the caller names.
    public static func contains(_ folder: String, _ path: String) -> Bool {
        let folder = folder.hasSuffix("/") && folder.count > 1 ? String(folder.dropLast()) : folder
        return folder == "/" || path == folder || path.hasPrefix(folder + "/")
    }

    /// Lexical only; "/private/tmp" and "/tmp" name the same folder (as in `SessionInsightCaller`).
    static func standardized(_ path: String) -> String {
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        return standard.hasPrefix("/private/") ? String(standard.dropFirst("/private".count)) : standard
    }
}

/// What a record file says about itself before its records are read: the CLI's session or thread
/// ID and the folder it ran in.
struct SessionHistoryHead {
    let nativeID: String?
    let workingDirectory: String?
    /// A Codex subagent or review thread (`session_meta.source.subagent`): its messages are not searched.
    var isSubagent = false

    /// Claude names the file after the session and writes `cwd` into its records; Codex's first
    /// record (`session_meta`) carries the thread ID and folder. `folder: false` takes the name only:
    /// with every record in scope a Claude record names its folder itself.
    static func read(_ file: SessionHistoryListing.File, lineBytes: Int, folder: Bool = true) -> Self {
        let stem = file.url.deletingPathExtension().lastPathComponent
        let named = file.format == .claude ? stem : (stem.count >= 36 ? String(stem.suffix(36)) : nil)
        guard folder || file.format == .codex, let handle = try? FileHandle(forReadingFrom: file.url) else {
            return Self(nativeID: named, workingDirectory: nil)
        }
        defer { try? handle.close() }
        var reader = SessionHistoryLineReader(
            handle: handle, offset: 0, maximumLineBytes: lineBytes, chunkBytes: 64 * 1024,
        )
        for _ in 0 ..< (file.format == .claude ? 64 : 1) {
            guard let line = reader.next() else { break }
            guard case let .record(range, _) = line,
                  let object = reader.withRecord(range, { record(in: $0, format: file.format) }) else { continue }
            if file.format == .codex {
                let payload = object["payload"] as? [String: Any]
                return Self(
                    nativeID: payload?["id"] as? String ?? named, workingDirectory: payload?["cwd"] as? String,
                    isSubagent: (payload?["source"] as? [String: Any])?["subagent"] != nil,
                )
            }
            if let directory = object["cwd"] as? String {
                return Self(nativeID: named, workingDirectory: directory)
            }
        }
        return Self(nativeID: named, workingDirectory: nil)
    }

    /// Only records that can carry the folder are decoded: a Claude transcript starts with
    /// snapshots and summaries without one.
    private static func record(
        in line: UnsafeMutableBufferPointer<UInt8>, format: SessionHistorySource.Format,
    ) -> [String: Any]? {
        guard let base = line.baseAddress else { return nil }
        let marker = format == .claude ? "\"cwd\"" : "\"session_meta\""
        guard strstr(UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self), marker) != nil else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(buffer: UnsafeBufferPointer(line))) as? [String: Any]
    }
}

/// The searchable text of one record: what the user wrote and what the agent answered.
enum SessionHistoryRecord {
    static func message(
        _ record: [String: Any], format: SessionHistorySource.Format,
    ) -> (role: SessionHistoryHit.Role, text: String)? {
        format == .claude ? claude(record) : codex(record)
    }

    /// The rules of `ClaudeTranscript`'s parser: no sidechain (subagent) or meta records, text
    /// blocks only (no tool results, tool calls or thinking), no harness text (`<command-…>`,
    /// `<system-reminder>`) in user records.
    private static func claude(_ record: [String: Any]) -> (role: SessionHistoryHit.Role, text: String)? {
        guard record["isSidechain"] as? Bool != true else { return nil }
        if let text = userChannelText(record) {
            return (.user, text)
        }
        let content = (record["message"] as? [String: Any])?["content"]
        switch record["type"] as? String {
        case "user":
            guard record["isMeta"] as? Bool != true else { return nil }
            let parts = (content as? String).map { [$0] } ?? texts(content, types: ["text"])
            return joined(parts.filter { !$0.hasPrefix("<") }).map { (.user, $0) }
        case "assistant":
            return joined(texts(content, types: ["text"])).map { (.assistant, $0) }
        default:
            return nil
        }
    }

    /// The user's text over a tile's socket, a peer record with this sender in a free tile and a queued
    /// command in a running turn. Mirrors `ClaudePeerTranscript.userMessage` (this feature does not
    /// import the adapter), checked by a test.
    private static func userChannelText(_ record: [String: Any]) -> String? {
        let attachment = record["attachment"] as? [String: Any]
        guard record["type"] as? String == "user" || attachment?["type"] as? String == "queued_command",
              let origin = record["origin"] as? [String: Any] ?? attachment?["origin"] as? [String: Any],
              origin["kind"] as? String == "peer", isUserChannelName(origin["name"] as? String)
        else { return nil }
        return (origin["body"] as? String).flatMap { joined([$0]) }
    }

    static let userChannelPrefix = "Terminal Cockpit · Nutzer · "

    private static func isUserChannelName(_ name: String?) -> Bool {
        guard let name, name.hasPrefix(userChannelPrefix) else { return false }
        let token = name.dropFirst(userChannelPrefix.count)
        return token.count == 12 && token.allSatisfy(\.isHexDigit)
    }

    /// `response_item` messages only: the `event_msg` copies would count every message twice.
    /// Codex also records its bootstrap (AGENTS.md, `<environment_context>`) as user messages.
    private static func codex(_ record: [String: Any]) -> (role: SessionHistoryHit.Role, text: String)? {
        guard record["type"] as? String == "response_item", let item = record["payload"] as? [String: Any],
              item["type"] as? String == "message", item["channel"] as? String != "analysis" else { return nil }
        let parts = texts(item["content"], types: ["input_text", "output_text", "text"])
        switch item["role"] as? String {
        case "user":
            return joined(parts.filter { !$0.hasPrefix("<") && !$0.hasPrefix("# AGENTS.md instructions") })
                .map { (.user, $0) }
        case "assistant":
            return joined(parts).map { (.assistant, $0) }
        default:
            return nil
        }
    }

    private static func texts(_ content: Any?, types: Set<String>) -> [String] {
        (content as? [[String: Any]] ?? []).compactMap { block in
            types.contains(block["type"] as? String ?? "") ? block["text"] as? String : nil
        }
    }

    private static func joined(_ parts: [String]) -> String? {
        let text = parts.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}
