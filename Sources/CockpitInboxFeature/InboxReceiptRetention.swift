import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Shared retention for the file-backed receipt inboxes (17.10.: `cockpit_session_reopen` refused every
/// request with `receipt_capacity` because finished receipts were never rotated). A finished receipt
/// older than `window` moves into `archiveName` below the inbox directory; it stays readable by its
/// request ID, so a late retry still returns the old outcome instead of acting again. Live capacity
/// counts only receipts that remain in the inbox directory. In-flight and uncertain receipts
/// (`unknown`, claims, routing evidence) are never archived; each inbox names its finished phases.
/// Runs inside `submit` under the inbox lock, which callers reach from the MCP helper process or an
/// off-main consumer, never from a view. Ceiling: the archive grows by one small file per finished
/// request; a periodic archive sweep is the upgrade if that ever becomes material.
public enum InboxReceiptRetention {
    public static let window: TimeInterval = 72 * 3600
    public static let liveCapacity = 512
    static let archiveName = "receipt-archive"

    public struct Entry: Equatable, Sendable {
        public let id: String
        public let finished: Bool
        public let updatedAt: Date

        public init(id: String, finished: Bool, updatedAt: Date) {
            self.id = id
            self.finished = finished
            self.updatedAt = updatedAt
        }
    }

    /// IDs of finished receipts whose last change lies at least `window` before `now`.
    public static func expired(_ entries: [Entry], now: Date, window: TimeInterval = window) -> [String] {
        entries.filter { $0.finished && now.timeIntervalSince($0.updatedAt) >= window }.map(\.id)
    }

    /// Archives expired receipts and reports whether one more live receipt fits.
    public static func admit(
        _ entries: [Entry], directory: URL, prefix: String, now: Date = Date(),
    ) throws -> Bool {
        let expired = expired(entries, now: now)
        if !expired.isEmpty {
            let archive = directory.appending(path: archiveName)
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
            for id in expired {
                let name = prefix + id + ".json"
                let source = directory.appending(path: name).path
                guard rename(source, archive.appending(path: name).path) == 0 || errno == ENOENT else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
        return entries.count - expired.count < liveCapacity
    }

    /// The live receipt file, or its archived copy when only that exists.
    public static func file(directory: URL, prefix: String, id: String) -> URL {
        let name = prefix + id + ".json"
        let live = directory.appending(path: name)
        let archived = directory.appending(path: archiveName).appending(path: name)
        guard !FileManager.default.fileExists(atPath: live.path),
              FileManager.default.fileExists(atPath: archived.path) else { return live }
        return archived
    }
}
