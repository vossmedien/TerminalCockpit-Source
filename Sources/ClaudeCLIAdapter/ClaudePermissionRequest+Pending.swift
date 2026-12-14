import Foundation

public extension ClaudePermissionRequest {
    /// The newest request of a tile written after its process started. An older revision's
    /// `permission-` file is deliberately invisible.
    static func pending(
        tile: UUID, since: Date? = nil, directory: URL = ClaudeUsageBridge.directory, now: Date = Date(),
    ) -> Self? {
        pending(tiles: [(tile, since)], directory: directory, now: now)[tile]
    }

    /// Every given tile's newest open request from ONE directory listing. The bridge directory keeps
    /// thousands of files of closed tiles (1898: 3317 files, `getattrlistbulk` per Claude tile and
    /// pass); only the names of matching request files are stat'ed. `listing` is a test seam.
    static func pending(
        tiles: [(tile: UUID, since: Date?)], directory: URL = ClaudeUsageBridge.directory, now: Date = Date(),
        listing: (URL) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] },
    ) -> [UUID: Self] {
        guard !tiles.isEmpty else { return [:] }
        var namesByTile: [String: [String]] = [:]
        for name in listing(directory) where name.hasPrefix(filePrefix) && !name.hasSuffix("-response.json") {
            let rest = name.dropFirst(filePrefix.count)
            guard rest.count > 38, rest.dropFirst(36).hasPrefix("__") else { continue }
            namesByTile[String(rest.prefix(36)), default: []].append(name)
        }
        var result: [UUID: Self] = [:]
        for (tile, since) in tiles {
            guard let names = namesByTile[tile.uuidString] else { continue }
            let candidates = names.compactMap { name -> (URL, Date)? in
                let url = directory.appending(path: name)
                guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true, let date = values.contentModificationDate,
                      since.map({ date >= $0 }) ?? true,
                      now.timeIntervalSince(date) < 300
                else { return nil }
                return (url, date)
            }.sorted { $0.1 > $1.1 }
            if let (url, _) = candidates.first, let data = try? Data(contentsOf: url),
               let request = parse(data, fileURL: url) {
                result[tile] = request
            }
        }
        return result
    }
}
