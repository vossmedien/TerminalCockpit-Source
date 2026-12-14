import CoreDomain
import Foundation

/// When and why a tile left the grid, so recently closed tiles can come back first.
enum CockpitClosedTiles {
    static let key = "cockpit.tiles.closed-at"
    private static let cache = RecordsCache()

    struct Record: Codable, Equatable {
        let closedAt: Date
        let automatic: Bool
    }

    static func record(_ id: SessionID, automatic: Bool, at date: Date = Date(), defaults: UserDefaults = .cockpit) {
        var records = all(defaults)
        records[id.rawValue.uuidString] = Record(closedAt: date, automatic: automatic)
        save(records, defaults)
    }

    static func forget(_ id: SessionID, defaults: UserDefaults = .cockpit) {
        var records = all(defaults)
        guard records.removeValue(forKey: id.rawValue.uuidString) != nil else { return }
        save(records, defaults)
    }

    static func record(for id: SessionID, defaults: UserDefaults = .cockpit) -> Record? {
        all(defaults)[id.rawValue.uuidString]
    }

    /// All recorded close dates, read once (a lookup per tile rereads the defaults bytes each time).
    static func closedDates(defaults: UserDefaults = .cockpit) -> [String: Date] {
        all(defaults).mapValues(\.closedAt)
    }

    /// Close dates of sessions that left the workspace; a closed live tile keeps its date.
    @discardableResult
    static func retain(sessions: Set<SessionID>, defaults: UserDefaults = .cockpit) -> Int {
        let records = all(defaults)
        let kept = records.filter { identifier, _ in
            guard let uuid = UUID(uuidString: identifier) else { return false }
            return sessions.contains(SessionID(rawValue: uuid))
        }
        guard kept.count != records.count else { return 0 }
        save(kept, defaults)
        return records.count - kept.count
    }

    /// Newest close first; tiles closed before this was recorded follow in their old order.
    static func sorted(_ sessions: [WorkspaceSession], defaults: UserDefaults = .cockpit) -> [WorkspaceSession] {
        let records = all(defaults)
        // Each close date looked up once and only indices sorted: the body sorted the sessions
        // themselves and formatted two UUIDs per comparison (sample of build 1603: ~2 % of the main thread).
        let closedAt = sessions.map { records[$0.id.rawValue.uuidString]?.closedAt }
        return order(closedAt).map { sessions[$0] }
    }

    /// Indices newest close first, then the unrecorded ones in their given order.
    static func order(_ closedAt: [Date?]) -> [Int] {
        closedAt.indices.sorted { lhs, rhs in
            switch (closedAt[lhs], closedAt[rhs]) {
            case let (left?, right?): left > right
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): lhs < rhs
            }
        }
    }

    private static func all(_ defaults: UserDefaults) -> [String: Record] {
        // Recheck the bytes on every read: another window or defaults writer can change them.
        cache.records(defaults: defaults, data: defaults.data(forKey: key))
    }

    private static func save(_ records: [String: Record], _ defaults: UserDefaults) {
        // Only the latest few hundred matter for "recently closed".
        let kept = records.sorted { $0.value.closedAt > $1.value.closedAt }.prefix(300)
        let saved = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        guard let data = try? JSONEncoder().encode(saved) else { return }
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else { return }
        cache.publish(saved, defaults: defaults, data: data)
    }

    private struct CacheEntry {
        // A cached defaults identity stays alive until its entry is evicted.
        let defaults: UserDefaults
        let data: Data?
        let records: [String: Record]
    }

    /// Only immutable value snapshots leave the lock; no sessions or UI state are retained.
    private final class RecordsCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CacheEntry] = []

        func records(defaults: UserDefaults, data: Data?) -> [String: Record] {
            lock.withLock {
                if let entry = entries.first(where: { $0.defaults === defaults }), entry.data == data {
                    return entry.records
                }
                let decoded = data.flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
                store(decoded, defaults: defaults, data: data)
                return decoded
            }
        }

        func publish(_ records: [String: Record], defaults: UserDefaults, data: Data) {
            lock.withLock { store(records, defaults: defaults, data: data) }
        }

        /// Called only with the lock held. Independent defaults suites must not share an entry.
        private func store(_ records: [String: Record], defaults: UserDefaults, data: Data?) {
            entries.removeAll { $0.defaults === defaults }
            entries.append(CacheEntry(defaults: defaults, data: data, records: records))
            if entries.count > 8 {
                entries.removeFirst()
            }
        }
    }
}

extension CockpitRootView {
    /// The tile closed last comes back, like a browser's "reopen closed tab".
    func reopenLastClosedTile() {
        guard let session = CockpitClosedTiles.sorted(workspaceTiles.closedSessions(in: allWorkspaceSessions)).first
        else { return }
        reopenTile(for: session)
    }
}
