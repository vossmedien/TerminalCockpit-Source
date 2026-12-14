import CompanionAPI
import Foundation
import VoiceConversationAPI

/// Records the identity before a dispatch. A crash may leave an uncertain request, but never
/// permits a second dispatch with the same UUID or a different turn under that UUID.
///
/// Texts are stored without keys, tokens and passwords (`redact`, the app's `redactSecrets`): every
/// iPhone turn sat here in plain text for a day (review of the audit, 30.09.2026). Authenticated retries
/// are bound to the original payload digest, never a hash of redacted words.
/// Legacy entries retain their old receipt but cannot adopt an authenticated payload.
struct CompanionVoiceLedger {
    private struct Authentication: Codable, Equatable {
        let payloadDigest: Data
        let pairID: UUID
        let epoch: UInt64
        let senderID: UUID
        let recipientID: UUID

        init(_ source: CompanionPayloadAuthentication) {
            payloadDigest = source.payloadDigest
            pairID = source.pairID
            epoch = source.epoch
            senderID = source.senderID
            recipientID = source.recipientID
        }
    }

    private struct Entry: Codable, Equatable {
        var request: VoiceBackendRequest
        let recordedAt: Date
        var reply: VoiceBackendReply?
        var published = false
        var requestRemoved = false
        var authentication: Authentication?
    }

    enum Pending {
        case publish(CompanionVoiceReply)
        case removeRequest(UUID)
    }

    private static let key = "cockpit.companion.voice-requests"
    private let defaults: UserDefaults
    private let redact: @Sendable (String) -> String
    private var entries: [UUID: Entry]
    private let isCorrupt: Bool

    init(defaults: UserDefaults, redact: @escaping @Sendable (String) -> String) {
        self.defaults = defaults
        self.redact = redact
        let saved = defaults.data(forKey: Self.key)
        let decoded = saved.flatMap { try? JSONDecoder().decode([UUID: Entry].self, from: $0) }
        isCorrupt = saved != nil && decoded == nil
        entries = decoded ?? [:]
        // What an earlier build wrote in plain text loses its secrets now.
        let clean = entries.mapValues { entry in
            var entry = entry
            entry.request = redacted(entry.request)
            entry.reply = entry.reply.map { .init(request: entry.request, status: $0.status, text: redact($0.text)) }
            return entry
        }
        if clean != entries {
            entries = clean
            save()
        }
    }

    func conflicts(
        _ request: VoiceBackendRequest, authentication: CompanionPayloadAuthentication? = nil,
    ) -> Bool {
        if let authentication, authentication.requestID != request.id {
            return true
        }
        return entries[request.id].map {
            !Self.sameTurn($0.request, request) || $0.authentication != authentication.map(Authentication.init)
        } ?? false
    }

    /// The same turn: request ID, conversation, turn and target. The stored words are redacted and
    /// cannot be compared.
    private static func sameTurn(_ stored: VoiceBackendRequest, _ request: VoiceBackendRequest) -> Bool {
        stored.id == request.id && stored.conversationID == request.conversationID
            && stored.turnID == request.turnID && stored.targetSessionID == request.targetSessionID
    }

    private func redacted(_ request: VoiceBackendRequest) -> VoiceBackendRequest {
        VoiceBackendRequest(
            id: request.id, conversationID: request.conversationID, turnID: request.turnID,
            targetSessionID: request.targetSessionID, text: redact(request.text),
        )
    }

    var isHealthy: Bool {
        !isCorrupt
    }

    mutating func begin(
        _ request: VoiceBackendRequest, now: Date, authentication: CompanionPayloadAuthentication? = nil,
    ) -> VoiceBackendReply? {
        if isCorrupt {
            return VoiceBackendReply(
                request: request,
                status: .failed,
                text: "Zustellverlauf ist beschädigt. Kein Auftrag wurde gesendet.",
            )
        }
        guard !conflicts(request, authentication: authentication) else {
            return VoiceBackendReply(
                request: request, status: .rejected,
                text: "Anfrage-ID gehört zu einem anderen Turn oder authentifizierten Inhalt.",
            )
        }
        if let existing = entries[request.id] {
            entries[request.id]?.published = false
            entries[request.id]?.requestRemoved = false
            save()
            return existing.reply ?? VoiceBackendReply(
                request: request, status: .failed,
                text: "Zustellung nach Unterbrechung unklar. Bitte den Sessionstand prüfen.",
            )
        }
        entries[request.id] = Entry(
            request: redacted(request), recordedAt: now, authentication: authentication.map(Authentication.init),
        )
        save()
        return nil
    }

    mutating func finish(_ reply: VoiceBackendReply) {
        guard var entry = entries[reply.requestID], reply.matches(entry.request) else { return }
        entry.reply = .init(request: entry.request, status: reply.status, text: redact(reply.text))
        entry.published = false
        entry.requestRemoved = false
        entries[reply.requestID] = entry
        save()
    }

    mutating func nextPending(excluding active: Set<UUID>) -> Pending? {
        guard !isCorrupt else { return nil }
        for id in entries.keys.sorted(by: {
            (entries[$0]?.recordedAt ?? .distantPast) < (entries[$1]?.recordedAt ?? .distantPast)
        }) {
            guard let entry = entries[id], !active.contains(id), !entry.requestRemoved else { continue }
            if entry.reply == nil {
                finish(.init(
                    request: entry.request, status: .failed,
                    text: "Zustellung nach Unterbrechung unklar. Bitte den Sessionstand prüfen.",
                ))
            }
            guard let ready = entries[id], let reply = ready.reply else { continue }
            if !ready.published {
                return .publish(CompanionVoiceReply(reply))
            }
            return .removeRequest(id)
        }
        return nil
    }

    mutating func markPublished(_ id: UUID) {
        entries[id]?.published = true
        save()
    }

    mutating func markRequestRemoved(_ id: UUID) {
        entries[id]?.requestRemoved = true
        save()
    }

    mutating func sealAfterDisconnect() {
        for id in entries.keys {
            entries[id]?.published = true
            entries[id]?.requestRemoved = true
        }
        save()
    }

    func expiredReplyIDs(now: Date) -> [UUID] {
        let cutoff = now.addingTimeInterval(-CompanionVoiceReply.retention)
        return entries.filter {
            $0.value.recordedAt < cutoff && $0.value.published && $0.value.requestRemoved
        }.map(\.key)
    }

    mutating func forgetExpired(_ ids: [UUID]) {
        for id in ids {
            entries[id] = nil
        }
        if !ids.isEmpty {
            save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
