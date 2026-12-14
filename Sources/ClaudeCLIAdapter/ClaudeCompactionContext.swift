import Foundation

/// Text the Cockpit hands a tile's Claude right after a compaction. The hook script prints the
/// tile's file on `SessionStart` with source `compact`; Claude Code adds a `SessionStart` hook's plain
/// stdout as context after the system prompt (hooks reference, checked 19.10.2026), so the stable
/// prompt start and its cache stay untouched. No model call: the composition root writes the file
/// beforehand and keeps it current, the hook only reads it. Tiles without a file get nothing, and so do
/// tiles whose file is older than `maximumAge`: a lead in the persistent PTY host keeps running while
/// the app is closed, and then nothing may refresh the file, so a stale state must not come back.
public enum ClaudeCompactionContext {
    static let filePrefix = "compaction-context-"
    /// The hook prints the file only while it is younger than this; the app renews it every 30 s.
    public static let maximumAge = 120
    /// Claude Code caps hook context at 10,000 characters and replaces longer output by a file
    /// path; the Cockpit's own limit is far below that.
    public static let byteLimit = 2048

    /// The lead state for a lead woken from sleep; the hook prints it once on `SessionStart` `resume`.
    static let wakeFilePrefix = "wake-context-"

    public static func fileURL(forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) -> URL {
        directory.appending(path: "\(filePrefix)\(tile.uuidString).md")
    }

    public static func wakeFileURL(forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) -> URL {
        directory.appending(path: "\(wakeFilePrefix)\(tile.uuidString).md")
    }

    /// Same rules as `write`; the hook removes the file once it printed it.
    @discardableResult
    public static func writeWake(
        _ text: String, forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory, now: Date = Date(),
    ) -> Bool {
        write(text, to: wakeFileURL(forTile: tile, directory: directory), directory: directory, now: now)
    }

    public static func removeWake(forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) {
        try? FileManager.default.removeItem(at: wakeFileURL(forTile: tile, directory: directory))
    }

    /// Writes the text atomically, or only renews the file's date when it is unchanged, so its age says
    /// when the Cockpit last confirmed it. Text above `byteLimit` is refused, never cut; a refused or
    /// failed write removes the old file, so no earlier state stands in for the current one.
    @discardableResult
    public static func write(
        _ text: String, forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory, now: Date = Date(),
    ) -> Bool {
        write(text, to: fileURL(forTile: tile, directory: directory), directory: directory, now: now)
    }

    private static func write(_ text: String, to url: URL, directory: URL, now: Date) -> Bool {
        let data = Data(text.utf8)
        guard !data.isEmpty, data.count <= byteLimit else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        do {
            if (try? Data(contentsOf: url)) == data {
                try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: url)
            return false
        }
    }

    public static func remove(forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) {
        let url = fileURL(forTile: tile, directory: directory)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
