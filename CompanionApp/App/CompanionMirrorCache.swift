import CompanionAPI
import Foundation

/// The typed view of the mirrored records. Built off the main thread for the cached mirror at launch.
struct CompanionMirror: Sendable {
    var heartbeat: CompanionHeartbeat?
    var orchestrator: CompanionOrchestratorSnapshot?
    var sessions: [UUID: CompanionSessionSnapshot]
    var questions: [String: CompanionQuestion]
    var inbox: [String: CompanionInboxEvent]
    var chat: [UUID: CompanionChatMessage]
    var results: [UUID: CompanionCommandResult]
    var voiceReplies: [UUID: CompanionVoiceReply]
    var receipts: [UUID: CompanionDeliveryReceipt]

    init(_ envelopes: [String: CompanionEnvelope]) {
        let all = Array(envelopes.values)
        heartbeat = all.lazy.compactMap { try? $0.decode(CompanionHeartbeat.self) }.first
        orchestrator = all.lazy.compactMap { try? $0.decode(CompanionOrchestratorSnapshot.self) }.first
        sessions = Self.index(all, by: \CompanionSessionSnapshot.sessionID)
        questions = Self.index(all, by: \CompanionQuestion.questionID)
        inbox = Self.index(all, by: \CompanionInboxEvent.eventID)
        chat = Self.index(all, by: \CompanionChatMessage.messageID)
        results = Self.index(all, by: \CompanionCommandResult.commandID)
        voiceReplies = Self.index(all, by: \CompanionVoiceReply.reply.requestID)
        receipts = Self.index(all, by: \CompanionDeliveryReceipt.commandID)
    }

    private static func index<Item: CompanionItem, Key: Hashable>(
        _ all: [CompanionEnvelope], by key: KeyPath<Item, Key>,
    ) -> [Key: Item] {
        let items = all.filter { $0.kind == Item.kind }.compactMap { try? $0.decode(Item.self) }
        return Dictionary(items.map { ($0[keyPath: key], $0) }, uniquingKeysWith: { first, _ in first })
    }
}

/// The mirror on disk (TC#59): a base snapshot plus a journal of the changes since. A refresh appends
/// only what changed; the base is written anew when the journal outgrows `compactionBytes`. The journal
/// belongs to its base's generation, so a crash between the two never replays old changes over a newer
/// base. Reading, decoding and writing run on this actor, never on the main thread.
actor CompanionMirrorCache {
    struct Loaded: Sendable {
        let envelopes: [String: CompanionEnvelope]
        let mirror: CompanionMirror
    }

    private struct Base: Codable {
        let generation: UUID
        let entries: [CachedEnvelope]
    }

    private struct Batch: Codable {
        let upserts: [CachedEnvelope]
        let deleted: [String]
    }

    static let compactionBytes = 1_000_000
    private let directory: URL
    private var envelopes: [String: CompanionEnvelope] = [:]
    /// Nil until a base of this format is on disk: the next write then writes one.
    private var generation: UUID?
    private var journalBytes = 0

    init(directory: URL) {
        self.directory = directory
    }

    private var baseURL: URL {
        directory.appendingPathComponent("companion-cache-v2.plist")
    }

    /// The single-file cache of earlier builds, read once and replaced by the first write.
    private var legacyURL: URL {
        directory.appendingPathComponent("companion-cache.plist")
    }

    private func journalURL(_ generation: UUID) -> URL {
        directory.appendingPathComponent("companion-cache-\(generation.uuidString).journal")
    }

    func load() -> Loaded {
        if let data = try? Data(contentsOf: baseURL), let base = try? PropertyListDecoder().decode(
            Base.self,
            from: data,
        ) {
            base.entries.forEach(adopt)
            let journal = (try? Data(contentsOf: journalURL(base.generation))) ?? Data()
            let (batches, intact) = Self.batches(in: journal)
            for batch in batches {
                apply(batch)
            }
            // A torn last append is dropped: its token was never saved. The next write starts a new base.
            generation = intact ? base.generation : nil
            journalBytes = journal.count
        } else if let data = try? Data(contentsOf: legacyURL),
                  let entries = try? PropertyListDecoder().decode([CachedEnvelope].self, from: data) {
            entries.forEach(adopt)
        }
        return Loaded(envelopes: envelopes, mirror: CompanionMirror(envelopes))
    }

    func record(upserts: [CompanionEnvelope], deleted: [String]) throws {
        let batch = Batch(upserts: upserts.map(Self.cached), deleted: deleted)
        apply(batch)
        guard let generation, journalBytes < Self.compactionBytes else { return try compact() }
        let encoded = try PropertyListEncoder().encode(batch)
        var frame = withUnsafeBytes(of: UInt32(encoded.count).littleEndian) { Data($0) }
        frame.append(encoded)
        let url = journalURL(generation)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(
                atPath: url.path, contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            )
        }
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: frame)
            journalBytes += frame.count
        } catch {
            // A torn append would hide every later one: the next write starts a new base instead.
            self.generation = nil
            throw error
        }
    }

    func reset() throws {
        envelopes = [:]
        try compact()
    }

    private func compact() throws {
        let next = UUID()
        let data = try PropertyListEncoder().encode(Base(generation: next, entries: envelopes.values.map(Self.cached)))
        try data.write(to: baseURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if let generation {
            try? FileManager.default.removeItem(at: journalURL(generation))
        }
        try? FileManager.default.removeItem(at: legacyURL)
        generation = next
        journalBytes = 0
    }

    private func adopt(_ entry: CachedEnvelope) {
        let envelope = CompanionEnvelope(
            kind: entry.kind, id: entry.id, schemaVersion: entry.schemaVersion, updatedAt: entry.updatedAt,
            payload: entry.payload,
        )
        envelopes[envelope.recordName] = envelope
    }

    private func apply(_ batch: Batch) {
        batch.upserts.forEach(adopt)
        for name in batch.deleted {
            envelopes[name] = nil
        }
    }

    private static func cached(_ envelope: CompanionEnvelope) -> CachedEnvelope {
        CachedEnvelope(
            kind: envelope.kind, id: envelope.id, schemaVersion: envelope.schemaVersion,
            updatedAt: envelope.updatedAt, payload: envelope.payload,
        )
    }

    /// Length-prefixed batches; false when the end is torn or unreadable.
    private static func batches(in journal: Data) -> ([Batch], Bool) {
        var batches: [Batch] = []
        var offset = journal.startIndex
        while offset < journal.endIndex {
            guard journal.endIndex - offset >= 4 else { return (batches, false) }
            let length = journal[offset ..< offset + 4].withUnsafeBytes { raw in
                Int(UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self)))
            }
            let start = offset + 4
            guard journal.endIndex - start >= length,
                  let batch = try? PropertyListDecoder().decode(Batch.self, from: journal[start ..< start + length])
            else { return (batches, false) }
            batches.append(batch)
            offset = start + length
        }
        return (batches, true)
    }
}
