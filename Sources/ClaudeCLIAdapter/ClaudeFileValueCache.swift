import Foundation
import Synchronization

/// What a small app-owned file decoded to while its identity, size and modification date stay. The
/// usage and cost readers listed, read and parsed every file on each quota pass although the status
/// line writers publish by rename (a changed file always has a new key). An invalid file is
/// remembered as nil too. Entries of deleted files are dropped when the reader meets the gap; a
/// reader that no longer visits a path keeps its entry until the cache passes `limit` and is emptied.
final class ClaudeFileValueCache<Value: Sendable>: Sendable {
    static var limit: Int {
        4096
    }

    private struct Entry { let status: ClaudeFileStatus; let value: Value? }

    private let entries = Mutex<[String: Entry]>([:])
    private let decodeCount = Mutex(0)

    /// Decodes done since launch, for tests.
    var decodes: Int {
        decodeCount.withLock { $0 }
    }

    /// The decoded value from the cache while the file is unchanged; nil when it is missing or invalid.
    func value(at url: URL, decode: (ClaudeFileStatus) -> Value?) -> Value? {
        let path = url.path
        guard let status = ClaudeFileStatus(url) else {
            entries.withLock { $0[path] = nil }
            return nil
        }
        if let hit = entries.withLock({ $0[path] }), hit.status == status {
            return hit.value
        }
        let value = decode(status)
        decodeCount.withLock { $0 += 1 }
        entries.withLock {
            if $0.count >= Self.limit {
                $0.removeAll(keepingCapacity: true)
            }
            $0[path] = Entry(status: status, value: value)
        }
        return value
    }
}
