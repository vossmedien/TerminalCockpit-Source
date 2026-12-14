import Foundation
import MacIntegration

/// Moves the business keys out of the preferences domain into their region files, losslessly.
///
/// Every start looks once, before the first read; after the first move nothing is left, so later
/// starts move nothing. A key found again was written there after its move: by a rolled-back build
/// that still wrote there, so the preferences copy wins. The file value it replaces is backed up
/// first (`migration-replaced-<ms>`) and counted in `replaced`, never dropped silently.
/// Unless the key still holds the value its newest `migration-backup-<ms>` took (the index
/// `migration-backups` names them): then it is a leftover of a run killed between writing the file
/// and releasing the key, the file stays newer and the key is only removed (`leftover`).
/// A rolled-back build writes a new value, so it differs.
///
/// Order per run: the backup of every key about to move, then each region taken over in memory,
/// written and read back, and only then its keys removed from the preferences. A region whose
/// backup or write fails is `kept`: its keys stay in the preferences until the writer's retry has
/// written the backups and the file, then it releases (removes) them. Its file is written as usual
/// meanwhile; a start before the release finds those keys as leftovers of the backup and keeps the
/// file. Only when the backup itself never reached the disk does the preferences copy win again,
/// with the file value in `migration-replaced-<ms>`.
/// The backup is the way back: `defaults import` restores it.
enum CockpitPersistenceMigration {
    struct Report: Equatable {
        /// Keys per region before the move, as the preferences held them.
        var before: [String: Int] = [:]
        /// Keys per region the files hold afterwards and that left the preferences.
        var moved: [String: Int] = [:]
        /// Regions whose keys stayed in the preferences until the writer's retry releases them.
        var kept: [String] = []
        /// File values per region that a key found again replaced; each is in the backup.
        var replaced: [String: Int] = [:]
        /// Keys per region found again unchanged since their last backup; the file value stayed.
        var leftover: [String: Int] = [:]
    }

    /// The app's run: the preferences domain of this bundle is the source.
    static func run(into defaults: CockpitPersistenceDefaults, domain: String) -> Report {
        let source = UserDefaults.standard
        return run(into: defaults, entries: source.persistentDomain(forName: domain) ?? [:]) {
            source.removeObject(forKey: $0)
        }
    }

    /// `entries` is the source as it is now; `remove` takes one moved key out of it, during the run
    /// or later on the writer's queue when a kept region is released.
    static func run(
        into defaults: CockpitPersistenceDefaults, entries: [String: Any], now: Date = Date(),
        remove: @escaping (String) -> Void,
    ) -> Report {
        let (groups, replaced, leftover) = sort(entries, into: defaults, remove: remove)
        guard !groups.isEmpty else { return Report(leftover: leftover) }
        var report = Report(before: groups.mapValues(\.count), leftover: leftover)
        let millis = Int((now.timeIntervalSince1970 * 1000).rounded())
        let flat = groups.values.reduce(into: [String: Any]()) { $0.merge($1) { _, new in new } }
        var backups: [(name: String, values: [String: Any])] = [("migration-backup-\(millis)", flat)]
        if !replaced.isEmpty {
            backups.append((name: "migration-replaced-\(millis)", values: replaced))
            report.replaced = replaced.keys.reduce(into: [:]) { counts, key in
                if let region = defaults.regions.region(for: key) {
                    counts[region.name, default: 0] += 1
                }
            }
        }
        guard var encoded = encode(backups),
              let index = try? PropertyListSerialization.data(
                  fromPropertyList: backupNames(in: defaults.store) + [backups[0].name], format: .binary, options: 0,
              )
        else {
            CockpitPersistenceDefaults.logger.error("defaults migration: backup not encodable; nothing moved")
            report.kept = groups.keys.sorted()
            return report
        }
        encoded.append((backupIndex, index))
        let unwritten = encoded.filter { !defaults.store.write($0.data, for: $0.name) }
        if !unwritten.isEmpty {
            CockpitPersistenceDefaults.logger.error("defaults migration: backup not written; held for the retry")
            defaults.awaitBackups(unwritten)
        }
        for (region, values) in groups.sorted(by: { $0.key < $1.key }) {
            if defaults.adopt(values, region: region, remove: remove) {
                report.moved[region] = values.count
            } else {
                report.kept.append(region)
            }
        }
        return report
    }

    /// The entries to move per region, the file values they replace, and the leftovers per region,
    /// which `remove` takes out of the source right away: the file already holds something newer.
    private static func sort(
        _ entries: [String: Any], into defaults: CockpitPersistenceDefaults, remove: (String) -> Void,
    ) -> (groups: [String: [String: Any]], replaced: [String: Any], leftover: [String: Int]) {
        var groups: [String: [String: Any]] = [:]
        var replaced: [String: Any] = [:]
        var leftover: [String: Int] = [:]
        var backedUp: [String: Any]?
        for (key, value) in entries {
            guard let region = defaults.regions.region(for: key) else { continue }
            if let current = defaults.storedValue(key), !isEqual(current)(value) {
                backedUp = backedUp ?? lastBackedUp(in: defaults.store)
                if let last = backedUp?[key], isEqual(last)(value) {
                    leftover[region.name, default: 0] += 1
                    remove(key)
                    continue
                }
                replaced[key] = current
            }
            groups[region.name, default: [:]][key] = value
        }
        return (groups, replaced, leftover)
    }

    /// Owner-only property lists, named by the time of the run.
    private static func encode(_ backups: [(name: String, values: [String: Any])]) -> [(name: String, data: Data)]? {
        var encoded: [(name: String, data: Data)] = []
        for backup in backups {
            guard let data = try? PropertyListSerialization.data(
                fromPropertyList: backup.values, format: .binary, options: 0,
            ) else { return nil }
            encoded.append((backup.name, data))
        }
        return encoded
    }

    /// The names of every `migration-backup-<ms>`, oldest first; the store is never listed.
    static let backupIndex = "migration-backups"

    private static func backupNames(in store: CockpitStateStore) -> [String] {
        guard case let .data(data) = store.read(backupIndex) else { return [] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] ?? []
    }

    /// Each key's value in the newest `migration-backup-<ms>` that holds it.
    private static func lastBackedUp(in store: CockpitStateStore) -> [String: Any] {
        var values: [String: Any] = [:]
        for name in backupNames(in: store) {
            guard case let .data(data) = store.read(name),
                  let backup = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
            else { continue }
            values.merge(backup) { _, newer in newer }
        }
        return values
    }

    private static func isEqual(_ lhs: Any) -> (Any) -> Bool {
        { rhs in (lhs as AnyObject).isEqual(rhs) }
    }

    /// Region names and counts only; the stored contents stay private.
    static func log(_ report: Report) {
        guard !report.before.isEmpty || !report.leftover.isEmpty else { return }
        let moved = counts(report.moved)
        let total = report.moved.values.reduce(0, +)
        let kept = report.kept.joined(separator: " ")
        let replaced = counts(report.replaced)
        let leftover = counts(report.leftover)
        CockpitPersistenceDefaults.logger.notice(
            """
            defaults migrated: \(total, privacy: .public) keys; \(moved, privacy: .public); \
            kept \(kept, privacy: .public); file values replaced (backed up) \(replaced, privacy: .public); \
            leftovers removed (file kept) \(leftover, privacy: .public)
            """,
        )
    }

    private static func counts(_ perRegion: [String: Int]) -> String {
        perRegion.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }
}
