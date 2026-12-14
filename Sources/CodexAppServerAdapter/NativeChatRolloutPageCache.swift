import CodexAPI
import Foundation

/// Finished rollout pages by file, cursor and file stamp. The iPhone history re-read every Codex
/// session's last pages every 15 s; with 49 sessions the unchanged files were opened, their header
/// verified, every line hashed and the account homes resolved again (1702: ~65 % of the app's
/// active samples). A hit needs the same resolved file with the same size, modification time and
/// inode; any append or replacement reads it again through the line memo.
/// Ceiling: at most `limit` pages, oldest use dropped first; pages are small (bounded messages).
final class NativeChatRolloutPageCache: @unchecked Sendable {
    struct Stamp: Equatable {
        let size: UInt64
        let modifiedAt: Date
        let inode: UInt64
    }

    private struct Entry {
        let stamp: Stamp
        let page: CodexVisibleHistoryPage
        var lastUse: UInt64
    }

    let limit: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var roots: [String: (paths: [String], at: Date)] = [:]

    init(limit: Int = 256) {
        self.limit = limit
    }

    static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modifiedAt = attributes[.modificationDate] as? Date,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else { return nil }
        return Stamp(size: size, modifiedAt: modifiedAt, inode: inode)
    }

    static func key(path: String, threadID: String, cursor: CodexVisibleHistoryCursor?) -> String {
        "\(path)|\(threadID)|\(cursor?.value ?? "end")"
    }

    func page(_ key: String, stamp: Stamp) -> CodexVisibleHistoryPage? {
        lock.withLock {
            guard var entry = entries[key], entry.stamp == stamp else { return nil }
            clock += 1
            entry.lastUse = clock
            entries[key] = entry
            return entry.page
        }
    }

    func store(_ page: CodexVisibleHistoryPage, key: String, stamp: Stamp) {
        lock.withLock {
            clock += 1
            entries[key] = Entry(stamp: stamp, page: page, lastUse: clock)
            while entries.count > limit, let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                entries[oldest.key] = nil
            }
        }
    }

    /// The resolved `sessions/` and `archived_sessions/` roots of these homes, re-resolved after
    /// 60 s so a moved account home is noticed; every read resolved ~20 symlinked paths before.
    func roots(for homes: [URL], now: Date = Date(), resolve: ([URL]) -> [String]) -> [String] {
        let key = homes.map(\.path).joined(separator: "\n")
        if let cached = lock.withLock({ roots[key] }), now.timeIntervalSince(cached.at) < 60 {
            return cached.paths
        }
        let paths = resolve(homes)
        lock.withLock { roots[key] = (paths, now) }
        return paths
    }
}
