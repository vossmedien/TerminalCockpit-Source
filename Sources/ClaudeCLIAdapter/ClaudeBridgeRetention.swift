import Foundation

/// Per-tile files of the bridge directory (`~/Library/Application Support/Terminal Cockpit/Claude`).
/// Nothing removed them, so closed tiles left thousands of files (1898: 3317). Account files
/// (`statusline*`, `api-cost-*`) and the hook scripts carry no tile id and are never touched.
public enum ClaudeBridgeRetention {
    /// Writers: ClaudeUsageBridge (tile-, api-console-), ClaudeHookState (hook-), ClaudePromptAcknowledgement,
    /// ClaudeCompactionContext (compaction-/wake-context-), ClaudePermissionRequest (request, response, journal),
    /// ClaudePromptFile (system-prompt-).
    private static let prefixes = [
        "tile-", "hook-", "prompt-acks-", "api-console-", "compaction-context-", "wake-context-",
        ClaudePermissionRequest.filePrefix, ClaudePermissionRequest.journalPrefix, ClaudePromptFile.filePrefix,
    ]

    /// The tile a per-tile file belongs to: a prefix, the tile UUID, then an extension or `__request`.
    static func tile(ofFileNamed name: String) -> UUID? {
        guard let prefix = prefixes.first(where: name.hasPrefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        guard rest.count > 36, let tile = UUID(uuidString: String(rest.prefix(36))) else { return nil }
        let tail = rest.dropFirst(36)
        return tail.hasPrefix(".") || (prefix == ClaudePermissionRequest.filePrefix && tail.hasPrefix("__"))
            ? tile : nil
    }

    /// Removes every file of the given tiles; returns how many went.
    @discardableResult
    public static func remove(tiles: Set<UUID>, directory: URL = ClaudeUsageBridge.directory) -> Int {
        guard !tiles.isEmpty else { return 0 }
        return removeFiles(directory: directory) { name, _ in tile(ofFileNamed: name).map(tiles.contains) ?? false }
    }

    /// Removes files of tiles that no longer exist (`isLive` false) and were last written `minimumAge` ago.
    /// `dryRun` only counts. The age guards tiles being created and files still written by a process the Cockpit lost
    /// track of.
    @discardableResult
    public static func sweepOrphans(
        isLive: (UUID) -> Bool, minimumAge: TimeInterval = 7 * 24 * 3600, now: Date = Date(),
        directory: URL = ClaudeUsageBridge.directory, dryRun: Bool = false,
    ) -> Int {
        removeFiles(directory: directory, dryRun: dryRun) { name, url in
            guard let tile = tile(ofFileNamed: name), !isLive(tile),
                  let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                  .contentModificationDate else { return false }
            return now.timeIntervalSince(modified) >= minimumAge
        }
    }

    private static func removeFiles(
        directory: URL, dryRun: Bool = false, where matches: (String, URL) -> Bool,
    ) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed = 0
        for name in names {
            let url = directory.appending(path: name)
            guard matches(name, url) else { continue }
            if dryRun || (try? FileManager.default.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }
}
