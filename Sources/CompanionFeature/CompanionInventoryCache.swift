import CompanionAPI
import Foundation

/// The orphan sweep's view of one zone between sweeps: the records the last read saw (no payloads) and
/// the change token it ended at, so the next sweep fetches only what changed since. Kept in defaults:
/// a restart then no longer reads the zone's whole history again (1,300 requests, 22 minutes).
struct CompanionInventoryCache: Codable {
    struct Entry: Codable {
        let kind: String
        let id: String
        let schemaVersion: Int
        let updatedAt: Date
    }

    var token: Data?
    var entries: [String: Entry] = [:]

    static func key(_ zone: CompanionZone) -> String {
        "companion.orphan-inventory.\(zone.rawValue)"
    }

    static func load(_ zone: CompanionZone, from defaults: UserDefaults) -> Self {
        defaults.data(forKey: key(zone)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save(_ zone: CompanionZone, to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key(zone))
    }

    mutating func apply(_ changes: CompanionInventoryChanges) {
        if changes.isComplete {
            entries = [:]
        }
        changes.deletedRecordNames.forEach { entries[$0] = nil }
        for item in changes.items {
            entries[item.recordName] = Entry(
                kind: item.kind.rawValue, id: item.id, schemaVersion: item.schemaVersion, updatedAt: item.updatedAt,
            )
        }
        token = changes.token
    }

    var items: [CompanionEnvelope] {
        entries.values.compactMap { entry in
            CompanionItemKind(rawValue: entry.kind).map {
                CompanionEnvelope(
                    kind: $0, id: entry.id, schemaVersion: entry.schemaVersion, updatedAt: entry.updatedAt,
                    payload: Data(),
                )
            }
        }
    }
}
