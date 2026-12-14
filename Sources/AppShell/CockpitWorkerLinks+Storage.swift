import Foundation
import MacIntegration
import os

/// The one JSON document of the worker links: in the user defaults for tests and older builds, in the
/// app's own file for the app. A document that cannot be read or written is never replaced.
enum CockpitWorkerLinksStorage {
    /// The persisted shape; absent fields come from documents written by older builds.
    struct Stored: Codable {
        var links: [String: WorkerLink] = [:]
        var approvals: [PendingDelegation] = []
        var inputs: [String: [String]] = [:]
        /// Missing in files saved before messages carried their sender.
        var senders: [String: [String: SessionInputSender]]?
        var queuedInputs: [String: [CockpitQueuedInput]]?
    }

    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "defaults")

    /// Sorted keys keep the bytes of an unchanged document identical, so a save can skip the write.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    /// Reads the file and moves a legacy defaults document out of the defaults once. Both copies can
    /// exist: a crash between writing the file and removing the key, or a rollback to a build that
    /// wrote there again. The union loses nothing; on the same identity the newer entry wins, because
    /// a rollback build writes without knowing the file and the source alone says nothing about age.
    /// An unreadable, unwritable or undecodable document is never replaced by an empty one.
    static func migrate(
        _ store: CockpitStateStore, key: String, legacy: Data?, defaults: UserDefaults,
    ) -> (data: Data?, writable: Bool) {
        switch store.read(key) {
        case let .unreadable(code):
            logger.error("worker links unreadable (errno \(code, privacy: .public)); not overwriting")
            return (legacy, false)
        case .missing:
            return adopt(store, key: key, legacy: legacy, defaults: defaults)
        case let .data(fileData):
            guard (try? JSONDecoder().decode(Stored.self, from: fileData)) != nil else {
                // A truncated file stays on disk for inspection; it must not become an empty document.
                guard let kept = store.quarantine(key) else {
                    logger.error("worker links undecodable and not quarantined; not overwriting")
                    return (nil, false)
                }
                logger.error("worker links undecodable; kept as \(kept.lastPathComponent, privacy: .public)")
                return adopt(store, key: key, legacy: legacy, defaults: defaults)
            }
            guard let legacy, let merged = merged(file: fileData, legacy: legacy) else {
                return (fileData, true)
            }
            guard store.write(merged, for: key) else {
                logger.error("merged worker links not written; keeping the defaults copy")
                return (merged, false)
            }
            defaults.removeObject(forKey: key)
            return (merged, true)
        }
    }

    /// No usable file: the defaults copy becomes the document, or an empty one starts. A corrupt
    /// defaults copy stays where it is instead of being written into the file.
    private static func adopt(
        _ store: CockpitStateStore, key: String, legacy: Data?, defaults: UserDefaults,
    ) -> (data: Data?, writable: Bool) {
        guard let legacy else { return (nil, true) }
        guard (try? JSONDecoder().decode(Stored.self, from: legacy)) != nil else {
            logger.error("defaults worker links undecodable; kept in the defaults, starting empty")
            return (nil, true)
        }
        guard store.write(legacy, for: key) else {
            logger.error("worker links file not written; keeping the defaults copy")
            return (legacy, false)
        }
        defaults.removeObject(forKey: key)
        return (legacy, true)
    }

    private static func merged(file: Data, legacy: Data) -> Data? {
        let decoder = JSONDecoder()
        guard let fileValue = try? decoder.decode(Stored.self, from: file),
              let legacyValue = try? decoder.decode(Stored.self, from: legacy)
        else { return nil }
        return try? encoder.encode(merge(file: fileValue, legacy: legacyValue))
    }

    /// Union of both copies; on the same identity the newer entry wins.
    static func merge(file: Stored, legacy: Stored) -> Stored {
        var merged = legacy
        for (key, link) in file.links {
            guard let current = merged.links[key] else {
                merged.links[key] = link
                continue
            }
            if isNewer(link, than: current) {
                merged.links[key] = link
            }
        }
        for approval in file.approvals where !merged.approvals.contains(where: { $0.id == approval.id }) {
            merged.approvals.append(approval)
        }
        if let fileQueued = file.queuedInputs {
            var queued = merged.queuedInputs ?? [:]
            for (key, entries) in fileQueued {
                var existing = queued[key] ?? []
                let ids = Set(existing.map(\.id))
                existing += entries.filter { !ids.contains($0.id) }
                queued[key] = existing
            }
            merged.queuedInputs = queued
        }
        for (key, texts) in file.inputs where merged.inputs[key] == nil {
            merged.inputs[key] = texts
        }
        if merged.senders == nil {
            merged.senders = file.senders
        }
        // A document with both shapes keeps the older `inputs` sessions visible as legacy entries.
        for (key, texts) in merged.inputs where merged.queuedInputs?[key] == nil {
            guard UUID(uuidString: key) != nil else { continue }
            merged.queuedInputs?[key] = texts.enumerated().map { position, text in
                CockpitQueuedInput(
                    id: CockpitQueuedInput.legacyID(session: key, position: position, text: text),
                    text: text, sender: merged.senders?[key]?[text] ?? .user, legacyDeliveryUncertain: true,
                )
            }
        }
        return merged
    }

    /// A report time proves more than a start; without one the start decides.
    static func isNewer(_ candidate: WorkerLink, than other: WorkerLink) -> Bool {
        (candidate.reportedAt ?? candidate.startedAt) > (other.reportedAt ?? other.startedAt)
    }
}
