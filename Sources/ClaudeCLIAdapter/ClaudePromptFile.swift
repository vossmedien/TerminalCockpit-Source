import Darwin
import Foundation

/// The appended system prompt of a Claude tile, handed over as a file (TC#126). On the command line it
/// was part of every tile's argv, so a `pkill -f "inhouse-run"` aimed at a build script matched the role
/// text and ended 44 tiles at once (18.11.2026). Claude Code 2.1.327 reads `--append-system-prompt-file`
/// once at start, unchanged as UTF-8, and appends it like `--append-system-prompt` (hidden option, probed
/// 18.11.2026); the recorded prompt element stays equal, so `ClaudePromptSnapshot` compares the same text.
///
/// One file per tile (`system-prompt-<tile>.md`, 0600) in the bridge directory; a launch rewrites it, and
/// `ClaudeBridgeRetention` removes it with the tile's other files when the tile is closed.
public enum ClaudePromptFile {
    public static let flag = "--append-system-prompt-file"
    static let filePrefix = "system-prompt-"

    public static func fileURL(forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) -> URL {
        directory.appending(path: "\(filePrefix)\(tile.uuidString).md")
    }

    /// The tile a launch belongs to; a launch without one (tests, free starts) uses its conversation.
    static func key(of request: ClaudeSessionLaunchRequest) -> UUID {
        request.extraEnvironment[ClaudeUsageBridge.tileVariable].flatMap(UUID.init(uuidString:))
            ?? request.start.sessionID
    }

    /// Writes `text` readable only by this user and returns its location. The temporary file gets 0600
    /// before any byte is in it, and the rename replaces an older prompt in one step.
    @discardableResult
    public static func write(_ text: String, forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) throws
        -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(forTile: tile, directory: directory)
        // Named like the tile's other files, so `ClaudeBridgeRetention` also takes one a crash left behind.
        let temporary = directory.appending(path: "\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600],
        ) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path]) }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.write(contentsOf: Data(text.utf8))
            guard rename(temporary.path, url.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return url
    }

    /// The prompt a command line hands over, from either flag; nil when the file is gone or unreadable.
    public static func prompt(in arguments: [String]) -> String? {
        if let index = arguments.firstIndex(of: "--append-system-prompt"), arguments.indices.contains(index + 1) {
            return arguments[index + 1]
        }
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return try? String(contentsOf: URL(fileURLWithPath: arguments[index + 1]), encoding: .utf8)
    }
}
