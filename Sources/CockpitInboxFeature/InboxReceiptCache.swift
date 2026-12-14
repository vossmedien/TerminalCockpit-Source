import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Receipt listings decoded every file of the shared inbox on every poll: with 2,885 files (1,897
/// orchestrator messages) seven utility threads of build 1558 kept parsing ISO dates and the app sat
/// at 164 % CPU (13.10., `sample`: NSISO8601DateFormatter ~4,200 samples, ICU mutex ~3,000). A listing
/// now decodes a file only when its inode, size or modification time changed since it was last read.
/// Every write publishes a new file by rename, so a changed receipt always has a new key, and each
/// listing still returns every receipt (old request IDs stay readable). Transitions keep reading the
/// file itself under their lock. Ceiling: entries of deleted files stay until the cache passes
/// `limit` and is emptied; a sweep by directory listing would be the upgrade.
public final class InboxReceiptCache: @unchecked Sendable {
    public static let shared = InboxReceiptCache()
    static let limit = 16384

    private struct Key: Equatable {
        let inode: UInt64
        let size: Int64
        let modified: timespec

        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.inode == rhs.inode && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
        }
    }

    private let lock = NSLock()
    private var entries: [String: (key: Key, value: any Sendable, decodes: Int)] = [:]
    /// Decodes done since launch, for the benchmark and diagnostics.
    public var decodes: Int {
        lock.withLock { decodeCount }
    }

    private var decodeCount = 0

    /// Decodes of the files directly in `directory` since the cache was last emptied at `limit`. Unlike
    /// `decodes` it is not moved by other readers of the shared cache, so a test can count the decodes
    /// of its own inbox. `directory` is compared as given, without resolving symlinks.
    public func decodes(in directory: URL) -> Int {
        let prefix = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        return lock.withLock {
            entries.reduce(0) { sum, entry in
                entry.key.hasPrefix(prefix) && !entry.key.dropFirst(prefix.count).contains("/")
                    ? sum + entry.value.decodes : sum
            }
        }
    }

    /// The decoded file, from the cache while the file is unchanged; nil when it does not exist.
    public func value<Value: Sendable>(
        at url: URL, decode: (URL) throws -> Value?,
    ) throws -> Value? {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return nil }
        let key = Key(inode: status.st_ino, size: status.st_size, modified: status.st_mtimespec)
        let path = url.path
        if let hit = lock.withLock({ entries[path] }), hit.key == key, let value = hit.value as? Value {
            return value
        }
        guard let value = try decode(url) else { return nil }
        lock.withLock {
            if entries.count >= Self.limit {
                entries.removeAll(keepingCapacity: true)
            }
            entries[path] = (key, value, (entries[path]?.decodes ?? 0) + 1)
            decodeCount += 1
        }
        return value
    }
}

/// One receipt kind's whole listing while the inbox directory is unchanged. The control cycles
/// listed the shared inbox (~7,000 files, 18.10.2026) and checked every receipt of their kind each
/// five-second tick (sample of build 1603: `SessionStopInbox.receipts` ~1.8 %, the workflow-task
/// listing ~1.3 % of the main thread). Adding, removing or renaming an entry changes the directory's
/// modification time, and every inbox write publishes by rename, so an unchanged directory holds the
/// same receipts. A listing is kept only when the directory did not change while it was read.
public final class InboxListingCache: @unchecked Sendable {
    public static let shared = InboxListingCache()

    struct Token: Equatable {
        let inode: UInt64
        let seconds: Int
        let nanoseconds: Int

        init?(_ directory: URL) {
            var status = stat()
            guard stat(directory.path, &status) == 0 else { return nil }
            inode = status.st_ino
            seconds = status.st_mtimespec.tv_sec
            nanoseconds = status.st_mtimespec.tv_nsec
        }

        var modifiedAt: TimeInterval {
            TimeInterval(seconds) + TimeInterval(nanoseconds) / 1_000_000_000
        }
    }

    private let lock = NSLock()
    private var entries: [String: (token: Token, value: any Sendable)] = [:]
    private var names: [String: (token: Token, names: [String])] = [:]
    private var listingLocks: [String: NSLock] = [:]
    /// The last listing of each folder and the sequence number it started with.
    private var lastListings: [String: (sequence: UInt64, names: [String])] = [:]
    private var sequence: UInt64 = 0
    private var listingCount = 0

    /// Listings read since launch rather than served from the cache, for tests and diagnostics.
    public var listings: Int {
        lock.withLock { listingCount }
    }

    /// The listing of `kind` in `directory`, read again only after the directory changed.
    public func receipts<Value: Sendable>(
        in directory: URL, kind: String, read: () throws -> [Value],
    ) throws -> [Value] {
        let key = directory.path + "|" + kind
        guard let before = Token(directory) else { return try read() }
        if let hit = lock.withLock({ entries[key] }), hit.token == before, let value = hit.value as? [Value] {
            return value
        }
        let listedAt = Date().timeIntervalSince1970
        let value = try read()
        lock.withLock {
            listingCount += 1
            // As for `names`: a change in the clock tick of `before` would keep its token.
            if Token(directory) == before, before.modifiedAt < listedAt - 0.01 {
                entries[key] = (before, value)
            }
        }
        return value
    }

    /// The entry names of `directory` (as `contentsOfDirectory(atPath:)`), listed again only after it
    /// changed. Every receipt kind and report poll listed the shared inbox itself each tick
    /// (19.10.2026, build 1612: `getattrlistbulk` under eight listings); a changed file content
    /// is the reader's own concern, as before. Readers that miss together after a write wait for one
    /// listing of the folder, and that listing reads names only (`readdir`, no attributes): with
    /// ~12,000 files build 2016 spent 488 of a 30 s sample in about 16 attribute listings of ~32 ms.
    public func names(in directory: URL) throws -> [String] {
        let path = directory.path
        guard let before = Token(directory) else { return try Self.entryNames(atPath: path) }
        if let hit = cachedNames(path, token: before) {
            return hit
        }
        let called = lock.withLock { sequence }
        return try listingLock(path).withLock {
            // Another reader may have listed this revision while this one waited. A listing that began
            // after this call began reflects the folder at or after the call, even when it could not be
            // kept for its revision (a write during or just before it).
            if let shared = lock.withLock({ lastListings[path] }), shared.sequence > called {
                return shared.names
            }
            guard let current = Token(directory) else { return try Self.entryNames(atPath: path) }
            if let hit = cachedNames(path, token: current) {
                return hit
            }
            let started = lock.withLock {
                sequence += 1
                return sequence
            }
            let listedAt = Date().timeIntervalSince1970
            let value = try Self.entryNames(atPath: path)
            lock.withLock {
                listingCount += 1
                lastListings[path] = (started, value)
                // A change in the same clock tick as `current` would keep its token; only a listing taken
                // clearly after the last change can stand for the directory until its token changes.
                if Token(directory) == current, current.modifiedAt < listedAt - 0.01 {
                    names[path] = (current, value)
                    // The kept revision now serves every reader; no second copy of the names.
                    lastListings[path] = nil
                }
            }
            return value
        }
    }

    private func cachedNames(_ path: String, token: Token) -> [String]? {
        lock.withLock { names[path].flatMap { $0.token == token ? $0.names : nil } }
    }

    private func listingLock(_ path: String) -> NSLock {
        lock.withLock {
            if let existing = listingLocks[path] {
                return existing
            }
            let created = NSLock()
            listingLocks[path] = created
            return created
        }
    }

    /// The names `contentsOfDirectory(atPath:)` returns, without "." and "..", read with `readdir`.
    static func entryNames(atPath path: String) throws -> [String] {
        guard let stream = opendir(path) else {
            throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown)
        }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else { break }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) {
                    String(cString: $0)
                }
            }
            if name != ".", name != ".." {
                result.append(name)
            }
        }
        guard errno == 0 else { throw CocoaError(.fileReadUnknown) }
        return result
    }
}
