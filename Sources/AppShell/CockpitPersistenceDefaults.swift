import AppKit
import Foundation
import MacIntegration
import os

public extension UserDefaults {
    /// The cockpit's defaults: business keys (`CockpitPersistenceRegions.cockpit`) live in files under
    /// `State/Defaults`, every other key passes through to `.standard`. Use it wherever the app used
    /// `.standard`; tests keep passing their own suites.
    static var cockpit: UserDefaults {
        CockpitPersistenceDefaults.shared
    }
}

/// A `UserDefaults` whose business keys live in one file per region instead of the preferences
/// domain. macOS encodes the whole domain on every write, on the writing thread, and refuses it at
/// 4 MB; a region file costs what its own region holds and is written off the main thread.
///
/// Values stay property-list values, so every existing reader keeps its decoding. An unreadable
/// region file is never replaced: its region keeps changes in memory only until the next start.
final class CockpitPersistenceDefaults: UserDefaults {
    let regions: CockpitPersistenceRegions
    let store: CockpitStateStore
    let fallback: UserDefaults
    private let lock = NSLock()
    private var loaded: [String: [String: Any]] = [:]
    private var unwritable: Set<String> = []
    /// Bytes of the last write per region; touched on the writer's queue only.
    private var written: [String: Data] = [:]
    /// Regions whose migrated preferences keys are not released yet, with what removes them there.
    /// Their files are written like any other; only the release waits for the migration backups.
    private var held: [String: (keys: [String], remove: (String) -> Void)] = [:]
    /// Migration backups that failed at the start; written before any held region is released.
    private var unwrittenBackups: [(name: String, data: Data)] = []
    private var writer: CockpitPersistenceWriter?
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "persistence")

    init(
        store: CockpitStateStore, fallback: UserDefaults = .standard,
        regions: CockpitPersistenceRegions = .cockpit, timing: CockpitPersistenceWriter.Timing = .init(),
    ) {
        self.store = store
        self.fallback = fallback
        self.regions = regions
        // A nil suite name is the app's own search list; Foundation refuses only the global domain.
        // swiftlint:disable:next force_unwrapping
        super.init(suiteName: nil)!
        writer = CockpitPersistenceWriter(timing: timing) { [weak self] region in
            self?.writeRegion(region) ?? true
        }
    }

    /// The app's instance: the business keys are migrated out of the preferences once, before the
    /// first read, and every pending region is written when the app quits.
    /// Every state behind it is guarded by its lock or owned by the writer's queue.
    nonisolated(unsafe) static let shared: CockpitPersistenceDefaults = {
        let directory = CockpitStateStore.standard.directory.appending(path: "Defaults", directoryHint: .isDirectory)
        let store = CockpitStateStore(directory: directory, pathExtension: "plist")
        let defaults = CockpitPersistenceDefaults(store: store)
        if let domain = Bundle.main.bundleIdentifier, domain.hasPrefix("de.exampleorg.TerminalCockpit"),
           !CockpitStateStore.standard.directory.path.hasPrefix(URL(fileURLWithPath: NSTemporaryDirectory()).path) {
            CockpitPersistenceMigration.log(CockpitPersistenceMigration.run(into: defaults, domain: domain))
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil,
        ) { _ in
            CockpitPersistenceDefaults.shared.flush()
        }
        return defaults
    }()

    // MARK: Region storage

    func isBusiness(_ key: String) -> Bool {
        regions.region(for: key) != nil
    }

    func storedValue(_ key: String) -> Any? {
        guard let region = regions.region(for: key) else { return fallback.object(forKey: key) }
        return lock.withLock { contentLocked(region.name)[key] }
    }

    /// Changes one business key and hands its region to the writer: urgent regions are on disk
    /// when this returns.
    func store(_ value: Any?, forKey key: String) {
        guard let region = regions.region(for: key) else { return }
        if let value, !PropertyListSerialization.propertyList(value, isValidFor: .binary) {
            Self.logger.error("not a property list; key \(key, privacy: .public) not stored")
            return
        }
        lock.withLock {
            var content = contentLocked(region.name)
            content[key] = value
            loaded[region.name] = content
        }
        switch region.urgency {
        case .immediate:
            writer?.writeNow(region.name)
        case .debounced:
            writer?.markChanged(region.name)
        }
    }

    /// Every business entry, all regions loaded.
    func businessEntries() -> [String: Any] {
        lock.withLock {
            var entries: [String: Any] = [:]
            for region in regions.all {
                entries.merge(contentLocked(region.name)) { _, new in new }
            }
            return entries
        }
    }

    /// Adds migrated entries to a region and writes it at once. `remove` takes the entries out of
    /// their source once the file holds that write, read back; returns whether that happened now.
    /// Otherwise the region stays held: the writer's retry writes and releases it, and until then
    /// the source keeps every entry, so the next start finds nothing older than the file.
    func adopt(_ entries: [String: Any], region: String, remove: @escaping (String) -> Void) -> Bool {
        lock.withLock {
            var content = contentLocked(region)
            content.merge(entries) { _, migrated in migrated }
            loaded[region] = content
            held[region] = (entries.keys.sorted(), remove)
        }
        writer?.writeNow(region)
        return lock.withLock { held[region] == nil }
    }

    /// Backups the migration could not write; a held region is released only after they are.
    func awaitBackups(_ backups: [(name: String, data: Data)]) {
        lock.withLock { unwrittenBackups += backups }
    }

    /// Writes every pending region now and waits for it.
    @discardableResult
    func flush() -> Bool {
        writer?.flush() ?? true
    }

    /// Regions still waiting for their debounced write, for tests.
    var pendingRegions: Set<String> {
        writer?.pendingRegions ?? []
    }

    private func contentLocked(_ region: String) -> [String: Any] {
        if let content = loaded[region] {
            return content
        }
        let content = loadLocked(region)
        loaded[region] = content
        return content
    }

    /// A missing file is an empty region; an unreadable or undecodable one is kept, never replaced.
    private func loadLocked(_ region: String) -> [String: Any] {
        switch store.read(region) {
        case .missing:
            return [:]
        case let .unreadable(code):
            unwritable.insert(region)
            Self.logger.error("region \(region, privacy: .public) unreadable (errno \(code, privacy: .public))")
            return [:]
        case let .data(data):
            if let content = (try? PropertyListSerialization.propertyList(from: data, format: nil))
                as? [String: Any] {
                return content
            }
            if store.quarantine(region) == nil {
                unwritable.insert(region)
            }
            Self.logger.error("region \(region, privacy: .public) undecodable; moved aside")
            return [:]
        }
    }

    /// Runs on the writer's queue: encodes the region's snapshot and replaces its file atomically.
    private func writeRegion(_ region: String) -> Bool {
        let snapshot: [String: Any]? = lock.withLock {
            unwritable.contains(region) ? nil : contentLocked(region)
        }
        guard let snapshot else { return true }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0)
        else { return false }
        let isHeld = lock.withLock { held[region] != nil }
        // Backups first where they can be written; a failed one holds only the release, not the file.
        let backedUp = !isHeld || writeBackups()
        if written[region] != data {
            guard store.write(data, for: region) else {
                if regions.region(for: region)?.urgency == .immediate {
                    Self.logger.error("immediate region \(region, privacy: .public) not written; kept in memory")
                }
                return false
            }
            written[region] = data
        }
        guard isHeld else { return true }
        // Released only once the backups exist: until then the preferences keep the way back.
        guard backedUp else {
            Self.logger.error("region \(region, privacy: .public) written; release waits for the migration backup")
            return false
        }
        return release(region, holding: data)
    }

    /// Writes the backups the migration still owes; true when none is left.
    private func writeBackups() -> Bool {
        let pending = lock.withLock { unwrittenBackups }
        let failed = pending.filter { !store.write($0.data, for: $0.name) }
        // Only the migration adds to the list, before the writer runs; the writer's queue empties it.
        lock.withLock { unwrittenBackups = failed }
        return failed.isEmpty
    }

    /// Takes a held region's keys out of their source once its file reads back as `data`.
    private func release(_ region: String, holding data: Data) -> Bool {
        guard store.read(region) == .data(data) else { return false }
        guard let source = lock.withLock({ held.removeValue(forKey: region) }) else { return true }
        source.keys.forEach(source.remove)
        return true
    }
}
