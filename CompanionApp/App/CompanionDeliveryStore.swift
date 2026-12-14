import Foundation

/// One local receipt journal, with a read-only migration from the previous Defaults representation.
/// A corrupt or inaccessible journal never becomes an empty, writable history.
@MainActor
struct CompanionDeliveryStore {
    static let maximumBytes = 4 * 1024 * 1024
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let legacy: () -> Data?
    private let validateMissing: () throws -> Void

    init(
        read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        legacy: @escaping () -> Data? = { nil }, validateMissing: @escaping () throws -> Void = {},
    ) {
        self.read = read
        self.write = write
        self.legacy = legacy
        self.validateMissing = validateMissing
    }

    static func file(
        url: URL, legacyDefaults: UserDefaults, marker: String = "companion.tracked-deliveries.file-v1",
    ) -> Self {
        Self(
            read: {
                do { return try Data(contentsOf: url) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            }, write: { data in
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                )
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                legacyDefaults.set(true, forKey: marker)
            }, legacy: { legacyDefaults.data(forKey: CompanionCommands.deliveriesKey) },
            validateMissing: {
                let value = legacyDefaults.object(forKey: marker)
                guard value == nil || value as? Bool == false else { throw Failure.unavailable }
            },
        )
    }

    static func standard() -> Self {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return versionedFile(
            url: directory.appending(path: "CompanionReceipts/tracked-deliveries.json"), legacyDefaults: .standard,
        )
    }

    #if DEBUG
        /// The demo's receipts live apart, so a demo launch leaves real ones untouched and no failed
        /// banner of an earlier demo covers the next one.
        static func demo(defaults: UserDefaults, keepsEntries: Bool) -> Self {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "CompanionReceiptsDemo")
            if !keepsEntries {
                try? FileManager.default.removeItem(at: directory)
            }
            return versionedFile(url: directory.appending(path: "tracked-deliveries.json"), legacyDefaults: defaults)
        }
    #endif

    /// One journal with a frozen old-opcode view; rollback must not lose every receipt to one new enum value.
    static func versionedFile(url: URL, legacyDefaults: UserDefaults) -> Self {
        let old = file(url: url, legacyDefaults: legacyDefaults)
        let current = file(
            url: url.deletingPathExtension().appendingPathExtension("v2.json"), legacyDefaults: legacyDefaults,
            marker: "companion.tracked-deliveries.file-v2",
        )
        return Self(read: {
            let entries: [TrackedDelivery]
            if let data = try current.read() {
                entries = try current.decoded(data)
            } else {
                try current.validateMissing()
                entries = []
            }
            let merged = try merging(old.load(), into: entries)
            return try JSONEncoder().encode(merged)
        }, write: { data in
            let entries = try current.decoded(data)
            // If the compatibility write fails, durable pending evidence remains; the caller refuses upload.
            try current.write(data)
            try old.save(entries.filter(\.command.isLegacyStorageCompatible))
        })
    }

    private static func merging(_ old: [TrackedDelivery], into current: [TrackedDelivery]) throws -> [TrackedDelivery] {
        let original = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        let legacy = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        guard old.allSatisfy({ original[$0.id] == nil
                || original[$0.id]?.command.legacyStorageView == $0.command.legacyStorageView
        }) else {
            throw Failure.corrupt
        }
        return current.map { entry in
            legacy[entry.id].map { entry.reconcilingLegacy($0) } ?? entry
        } + old.filter { original[$0.id] == nil }
    }

    func load() throws -> [TrackedDelivery] {
        if let bytes = try read() {
            return try decoded(bytes)
        }
        try validateMissing()
        guard let bytes = legacy() else { return [] }
        let entries = try decoded(bytes)
        // Preserve all legacy receipts, including expired and uncertain ones, before using the journal.
        try save(entries)
        return entries
    }

    func save(_ entries: [TrackedDelivery]) throws {
        guard Set(entries.map(\.id)).count == entries.count else { throw Failure.corrupt }
        let bytes = try JSONEncoder().encode(entries)
        guard bytes.count <= Self.maximumBytes else { throw Failure.capacity }
        try write(bytes)
    }

    private func decoded(_ bytes: Data) throws -> [TrackedDelivery] {
        guard bytes.count <= Self.maximumBytes else { throw Failure.capacity }
        let entries = try JSONDecoder().decode([TrackedDelivery].self, from: bytes)
        guard Set(entries.map(\.id)).count == entries.count else { throw Failure.corrupt }
        return entries
    }

    enum Failure: LocalizedError, Equatable {
        case capacity, unavailable, corrupt, existing

        var errorDescription: String? {
            switch self {
            case .capacity:
                String(
                    localized: "Nicht gesendet – der lokale Zustellverlauf ist voll. Offene Belege bleiben erhalten.",
                )
            case .unavailable, .corrupt:
                String(localized: "Der lokale Zustellverlauf ist nicht verfügbar. Es wurde nichts erneut gesendet.")
            case .existing:
                String(
                    localized: "Nachricht bereits erfasst. Bitte bestehenden Versandstatus prüfen.",
                )
            }
        }
    }
}
