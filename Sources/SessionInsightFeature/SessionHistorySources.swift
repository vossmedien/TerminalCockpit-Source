import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// One folder of session records a CLI writes itself.
public struct SessionHistorySource: Equatable, Sendable {
    public enum Format: String, Codable, Sendable {
        /// `<config>/projects/<folder>/<session>.jsonl`; subagent transcripts lie one level deeper.
        case claude
        /// `<home>/sessions/**/rollout-<time>-<thread>.jsonl` (also `archived_sessions`).
        case codex
    }

    public let format: Format
    public let root: URL

    public init(format: Format, root: URL) {
        self.format = format
        self.root = root
    }

    /// The user's own `~/.claude` and `~/.codex`, then each Cockpit account's `ClaudeConfig` and
    /// `CodexHome` (`Accounts/<id>/`, the layout of `AccountProfileRegistry` and `ClaudeAuth`).
    /// Reads the file system: never on the main actor.
    public static func standard(home: URL = userHome) -> [SessionHistorySource] {
        let accounts = home.appending(path: "Library/Application Support/Terminal Cockpit/Accounts")
        let profiles = (try? FileManager.default.contentsOfDirectory(
            at: accounts, includingPropertiesForKeys: nil, options: .skipsHiddenFiles,
        )) ?? []
        let configurations = [home.appending(path: ".claude")] + profiles.map { $0.appending(path: "ClaudeConfig") }
        let codexHomes = [home.appending(path: ".codex")] + profiles.map { $0.appending(path: "CodexHome") }
        let sources = configurations.map { Self(format: .claude, root: $0.appending(path: "projects")) }
            + codexHomes.flatMap { home in
                ["sessions", "archived_sessions"].map { Self(format: .codex, root: home.appending(path: $0)) }
            }
        var seen = Set<String>()
        return sources.filter { source in
            var isDirectory: ObjCBool = false
            let path = source.root.resolvingSymlinksInPath().path
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
                && seen.insert(path).inserted
        }
    }

    /// The account's real home, also when an agent runs with an isolated `HOME`.
    public static var userHome: URL {
        guard let directory = getpwuid(getuid())?.pointee.pw_dir else {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    }
}

/// The record files of all sources, newest first, as one page run reads them.
public struct SessionHistoryListing: Sendable {
    struct File: Sendable {
        let url: URL
        let format: SessionHistorySource.Format
        let modified: Date
        let size: UInt64

        /// Newest first; the path orders files written in the same instant.
        static func precedes(_ first: Self, _ second: Self) -> Bool {
            first.modified == second.modified ? first.url.path < second.url.path : first.modified > second.modified
        }
    }

    let files: [File]
    /// Files beyond the listing ceiling (the oldest); no page reaches them.
    public let unreachableFiles: Int

    public var count: Int {
        files.count
    }

    /// Ceiling: a file the cursor's page had not reached and that changed since moved in front of
    /// the cursor and is not revisited; the cursor's own file is continued wherever it moved.
    func order(after cursor: SessionHistoryCursor?) -> [(file: File, start: UInt64)] {
        guard let cursor else { return files.map { ($0, 0) } }
        let anchor = File(
            url: URL(fileURLWithPath: cursor.path), format: .claude,
            modified: Date(timeIntervalSinceReferenceDate: cursor.modified), size: 0,
        )
        let current = files.first { $0.url.path == cursor.path && $0.size >= cursor.offset }
        let rest = files.filter { $0.url.path != cursor.path && File.precedes(anchor, $0) }
        return (current.map { [($0, cursor.offset)] } ?? []) + rest.map { ($0, 0) }
    }

    static func files(in source: SessionHistorySource) -> [File] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
        switch source.format {
        case .claude:
            // Only `<folder>/<session>.jsonl`: subagent transcripts (`<session>/subagents/`) are not read.
            return contents(of: source.root, keys: keys).filter { isDirectory($0) }.flatMap { folder in
                contents(of: folder, keys: keys).compactMap { file(at: $0, format: .claude) }
            }
        case .codex:
            let enumerator = FileManager.default.enumerator(
                at: source.root, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles,
            )
            return (enumerator?.allObjects as? [URL] ?? []).compactMap { url in
                url.lastPathComponent.hasPrefix("rollout-") ? file(at: url, format: .codex) : nil
            }
        }
    }

    private static func contents(of folder: URL, keys: Set<URLResourceKey>) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles,
        )) ?? []
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private static func file(at url: URL, format: SessionHistorySource.Format) -> File? {
        guard url.pathExtension == "jsonl",
              let values = try? url.resourceValues(forKeys: [
                  .isRegularFileKey,
                  .contentModificationDateKey,
                  .fileSizeKey,
              ]),
              values.isRegularFile == true else { return nil }
        return File(
            url: url, format: format, modified: values.contentModificationDate ?? .distantPast,
            size: UInt64(values.fileSize ?? 0),
        )
    }
}

/// Where a page stopped: the file (path and the modification time it was listed with) and the byte
/// offset after the last record it read. Opaque to callers.
struct SessionHistoryCursor: Codable, Equatable {
    let path: String
    /// `timeIntervalSinceReferenceDate`, Date's own representation, so it survives JSON exactly.
    let modified: Double
    let offset: UInt64

    init(file: SessionHistoryListing.File, offset: UInt64) {
        path = file.url.path
        modified = file.modified.timeIntervalSinceReferenceDate
        self.offset = offset
    }

    init(encoded: String) throws {
        var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let cursor = try? JSONDecoder().decode(Self.self, from: data) else {
            throw SessionHistoryError.invalidCursor
        }
        self = cursor
    }

    var encoded: String {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        return data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
