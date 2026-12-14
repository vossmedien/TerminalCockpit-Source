import CompanionAPI
import Foundation

/// One private echo file. Reading it preserves every stored identity and never schedules an upload.
@MainActor
enum CompanionChatOutbox {
    static let limit = CompanionChatRetention.settledLimit
    private static var url: URL {
        CompanionAppGroup.containerURL.appendingPathComponent("companion-chat-outbox.plist")
    }

    #if DEBUG
        private static var demoURL: URL {
            CompanionAppGroup.containerURL.appendingPathComponent("companion-chat-outbox-demo.plist")
        }

        /// Like the demo's delivery ledger: messages of an earlier demo must not turn up in this one.
        static func resetDemo() {
            try? FileManager.default.removeItem(at: demoURL)
            try? FileManager.default.removeItem(at: Store.currentFile(of: demoURL))
        }
    #endif

    static func load() throws -> [OutgoingChat] {
        try Store.standard.load()
    }

    static func save(_ entries: [OutgoingChat]) -> Bool {
        do {
            _ = try Store.standard.save(entries)
            return true
        } catch {
            return false
        }
    }

    static func reconciled(_ entries: [OutgoingChat], with sync: CompanionSync) -> [OutgoingChat] {
        entries.map { entry in
            var updated = entry
            if let result = sync.results[entry.plannedCommandID], entry.matches(result) {
                updated.verdict = result
            }
            if let message = sync.chat[entry.plannedCommandID], entry.matches(message) {
                updated.receivedAt = message.createdAt
            }
            return updated
        }
    }

    /// Existing plist format/path, with narrowly injected IO for synthetic storage-failure regressions.
    @MainActor
    struct Store {
        let read: () throws -> Data?
        let write: (Data) throws -> Void

        static var standard: Self {
            #if DEBUG
                // A demo on a paired iPhone must not show or touch the real messages.
                if CompanionRouter.isDemo {
                    return versionedFile(
                        url: CompanionChatOutbox.demoURL,
                        defaults: UserDefaults(suiteName: "companion.demo") ?? .standard,
                    )
                }
            #endif
            return versionedFile(url: CompanionChatOutbox.url, defaults: .standard)
        }

        static func file(url: URL) -> Self {
            Self(read: {
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    guard let size = attributes[.size] as? NSNumber,
                          size.int64Value >= 0, size.int64Value <= Int64(CompanionChatRetention.maximumBytes) else {
                        throw CompanionChatRetention.Failure.capacity
                    }
                    return try Data(contentsOf: url)
                } catch let error as CocoaError
                    where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return nil }
            }, write: { data in
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                )
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            })
        }

        func load() throws -> [OutgoingChat] {
            guard let data = try read() else { return [] }
            return try decoded(data).map { entry in
                var restored = entry
                restored.thumbnail = entry.image.flatMap { ChatImage.thumbnail($0, maxSide: 520) }
                if entry.uploadInFlight {
                    // Saved before upload completed: preserve its original ID and uncertainty after restart.
                    restored.uploadInFlight = false
                    restored.uploadUncertain = true
                }
                return restored
            }
        }

        /// No memory commit or upload before this succeeds. A corrupt/changed file cannot be reset silently.
        func save(_ entries: [OutgoingChat]) throws -> [OutgoingChat] {
            try CompanionChatRetention.validateIdentities(entries)
            let retained = CompanionChatRetention.retained(entries)
            try CompanionChatRetention.validate(retained)
            if let old = try read() {
                try CompanionChatRetention.validatePreservation(
                    previous: decoded(old), candidate: entries, retained: retained,
                )
            }
            try write(encoded(retained))
            return retained
        }

        private func encoded(_ entries: [OutgoingChat]) throws -> Data {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let bytes = try encoder.encode(entries)
            guard bytes.count <= CompanionChatRetention.maximumBytes
            else { throw CompanionChatRetention.Failure.capacity }
            return bytes
        }

        private func decoded(_ data: Data) throws -> [OutgoingChat] {
            guard data.count <= CompanionChatRetention.maximumBytes
            else { throw CompanionChatRetention.Failure.capacity }
            let entries = try PropertyListDecoder().decode([OutgoingChat].self, from: data)
            try CompanionChatRetention.validate(entries)
            return entries
        }
    }
}

extension CompanionChatOutbox.Store {
    static func currentFile(of url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("v2.plist")
    }

    /// One echo history, two format views. Legacy retry cannot strip a project target into global chat.
    static func versionedFile(url: URL, defaults: UserDefaults) -> Self {
        let legacy = file(url: url)
        let current = file(url: currentFile(of: url))
        let marker = "companion.chat-outbox.file-v2"
        let persist: (Data) throws -> Void = { bytes in
            let entries = try current.decoded(bytes)
            let oldView = entries
                .filter { !$0.isProjectChat && ($0.chatAction == nil || $0.chatAction == "chat") }
            try current.write(bytes)
            defaults.set(true, forKey: marker)
            // The omitted original echoes remain in v2 before the compatibility view is changed.
            try legacy.write(current.encoded(oldView))
        }
        return Self(read: {
            let currentBytes = try current.read()
            if currentBytes == nil {
                let value = defaults.object(forKey: marker)
                guard value == nil || value as? Bool == false else {
                    throw CompanionChatRetention.Failure.unavailable
                }
            }
            let original = try currentBytes.map(current.decoded) ?? []
            let legacyBytes = try legacy.read()
            let old = try legacyBytes.map(legacy.decoded) ?? []
            let merged = try mergeEchoes(old, into: original)
            let bytes = try current.encoded(merged)
            if (currentBytes == nil && legacyBytes != nil)
                || old.contains(where: { $0.isProjectChat || !$0.hasSupportedChatAction }) {
                try persist(bytes)
            }
            return bytes
        }, write: persist)
    }

    private static func mergeEchoes(_ old: [OutgoingChat], into current: [OutgoingChat]) throws -> [OutgoingChat] {
        let existing = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        let normalized = try old.map { entry in
            guard let original = existing[entry.id] else { return entry }
            guard entry.preservesEchoContent(of: original)
            else { throw CompanionChatRetention.Failure.unavailable }
            if entry.plannedCommandID != original.plannedCommandID {
                guard !original.isProjectChat, original.hasSupportedChatAction, entry.hasSupportedChatAction,
                      entry.plannedAt > original.plannedAt else { throw CompanionChatRetention.Failure.unavailable }
                let attempt = entry.legacyAttempt()
                guard existing[attempt.id].map({ attempt.preservesEchoWire(of: $0) }) ?? true
                else { throw CompanionChatRetention.Failure.unavailable }
                return attempt
            }
            guard entry.plannedAt == original.plannedAt else { throw CompanionChatRetention.Failure.unavailable }
            return entry
        }
        try CompanionChatRetention.validateIdentities(normalized)
        let previous = Dictionary(uniqueKeysWithValues: normalized.map { ($0.id, $0) })
        let merged = current.map { entry in
            previous[entry.id].map { entry.reconcilingLegacy($0) } ?? entry
        } + normalized.filter { existing[$0.id] == nil }
        try CompanionChatRetention.validateIdentities(merged)
        let retained = CompanionChatRetention.retained(merged)
        try CompanionChatRetention.validate(retained)
        return retained
    }
}
