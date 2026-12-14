import CoreDomain
import Foundation
import SessionFeature

extension CockpitRunningSessionMemory {
    private static let sleepPrefix = "cockpit.resources.sleep."
    private static let usePrefix = "cockpit.resources.last-use."

    static func resourceLastUse(_ defaults: UserDefaults) -> [SessionID: Date] {
        Dictionary(uniqueKeysWithValues: defaults.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix(usePrefix), let id = UUID(uuidString: String(key.dropFirst(usePrefix.count))),
                  let date = value as? Date else { return nil }
            return (SessionID(rawValue: id), date)
        })
    }

    static func recordResourceUse(_ id: SessionID, at date: Date, defaults: UserDefaults) -> Bool {
        let key = usePrefix + id.rawValue.uuidString
        defaults.set(date, forKey: key)
        return defaults.synchronize() && defaults.object(forKey: key) as? Date == date
    }

    /// Reuse the existing restart-memory owner; per-session keys avoid whole-map lost updates.
    static func sleepRecords(
        _ defaults: UserDefaults,
    ) -> (records: [SessionID: SessionSleepRecord], unreadable: Set<SessionID>) {
        var records: [SessionID: SessionSleepRecord] = [:]
        var unreadable = Set<SessionID>()
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(sleepPrefix) {
            guard let uuid = UUID(uuidString: String(key.dropFirst(sleepPrefix.count))) else { continue }
            let id = SessionID(rawValue: uuid)
            guard let data = value as? Data,
                  let record = try? JSONDecoder().decode(SessionSleepRecord.self, from: data),
                  record.anchor.reference.id == id, record.anchor.isValid else {
                unreadable.insert(id)
                continue
            }
            records[id] = record.restored()
        }
        return (records, unreadable)
    }

    /// A provider switch cannot resume the old provider's sleep: its anchor is bound to the old
    /// provider and thread. The record is removed, so the tile starts fresh on the new binding.
    static func removeSleep(_ id: SessionID, defaults: UserDefaults) throws {
        let key = sleepPrefix + id.rawValue.uuidString
        defaults.removeObject(forKey: key)
        guard defaults.synchronize(), defaults.object(forKey: key) == nil else {
            throw CockpitResourceControlError.persistenceUnconfirmed
        }
    }

    static func recordSleep(_ record: SessionSleepRecord, defaults: UserDefaults) throws {
        let data = try JSONEncoder().encode(record)
        let key = sleepPrefix + record.anchor.reference.id.rawValue.uuidString
        defaults.set(data, forKey: key)
        // The same durable write/readback boundary protects native restart authorizations.
        guard defaults.synchronize(), defaults.data(forKey: key) == data else {
            throw CockpitResourceControlError.persistenceUnconfirmed
        }
    }
}
