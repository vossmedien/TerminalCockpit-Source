import Foundation

/// Where Claude Code keeps a session's transcript: `<config>/projects/<folder>/<id>.jsonl`, the
/// folder being the working directory with every character other than a letter or digit
/// replaced by a dash.
public enum ClaudeTranscriptStore {
    public static func transcriptExists(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
    ) -> Bool {
        let file = transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory,
            configurationDirectory: configurationDirectory, home: home,
        )
        return FileManager.default.fileExists(atPath: file.path)
    }

    public static func transcriptURL(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
    ) -> URL {
        let root = configurationDirectory ?? home.appendingPathComponent(".claude", isDirectory: true)
        let candidates = folderNames(for: workingDirectory).map { folder in
            root.appendingPathComponent("projects", isDirectory: true)
                .appendingPathComponent(folder, isDirectory: true)
                .appendingPathComponent("\(sessionID.uuidString.lowercased()).jsonl")
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? candidates[0]
    }

    /// Every file of the session, the expected one first. Claude names its folder after the directory it
    /// started in, which a moved or removed worktree no longer gives; the session ID is unique per
    /// conversation, but one resumed from another folder leaves a file in each (TC#101).
    public static func locations(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
    ) -> [URL] {
        let expected = transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory,
            configurationDirectory: configurationDirectory, home: home,
        )
        let projects = expected.deletingLastPathComponent().deletingLastPathComponent()
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ??
            []
        let others = folders.map { $0.appendingPathComponent(expected.lastPathComponent) }.filter {
            $0.standardizedFileURL != expected.standardizedFileURL && FileManager.default.fileExists(atPath: $0.path)
        }
        return (FileManager.default.fileExists(atPath: expected.path) ? [expected] : []) + others
    }

    /// Whether the newest bytes of a transcript hold one of `tokens`, in whatever record they landed:
    /// a tool result counts as much as a message. Bounded, so a long conversation stays cheap to poll.
    public static func tail(of file: URL, holdsAnyOf tokens: [String], limit: UInt64 = 8 * 1024 * 1024) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: size - min(size, limit))) != nil,
              let bytes = try? handle.readToEnd() else { return false }
        return tokens.contains { bytes.range(of: Data($0.utf8)) != nil }
    }

    /// The conversations Claude created for this working directory inside `window`, by file creation;
    /// nil when the folder cannot be read. An empty list proves that no Claude CLI started a conversation.
    public static func conversationIDs(
        workingDirectory: URL, configurationDirectory: URL?, createdIn window: ClosedRange<Date>,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
    ) -> [String]? {
        let root = configurationDirectory ?? home.appendingPathComponent(".claude", isDirectory: true)
        var ids: [String] = []
        for folder in folderNames(for: workingDirectory) {
            let directory = root.appendingPathComponent("projects", isDirectory: true)
                .appendingPathComponent(folder, isDirectory: true)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.creationDateKey],
            ) else { return nil }
            for file in files where file.pathExtension == "jsonl" {
                guard let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
                else { return nil }
                if window.contains(created) {
                    ids.append(file.deletingPathExtension().lastPathComponent)
                }
            }
        }
        return ids.sorted()
    }

    /// Claude Code names the folder after its resolved working directory. The lexical `/tmp`
    /// alias is included even when a lost child directory prevents symlink resolution.
    static func folderNames(for directory: URL) -> [String] {
        let directories = [directory, directory.resolvingSymlinksInPath(), privateTemporaryAlias(for: directory)]
            .compactMap(\.self)
        return directories.reduce(into: [String]()) { names, candidate in
            let name = folderName(for: candidate)
            if !names.contains(name) {
                names.append(name)
            }
        }
    }

    static func privateTemporaryAlias(for directory: URL) -> URL? {
        let path = directory.standardizedFileURL.path
        guard path == "/tmp" || path.hasPrefix("/tmp/") else { return nil }
        return URL(fileURLWithPath: "/private" + path, isDirectory: true)
    }

    static func folderName(for directory: URL) -> String {
        // Foundation standardization strips /private from /private/tmp on macOS. Claude's
        // on-disk key preserves it, so keep each explicitly enumerated spelling intact.
        String(directory.path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }
}
