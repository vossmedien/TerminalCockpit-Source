import CloudKit
import CompanionAPI
import Foundation
import VoiceConversationAPI
import VoiceConversationFeature

/// One conditional CloudKit record is the lease for active speech, independent of command polling.
/// It uses the existing private encrypted payload; no new server or schema fields are needed.
@MainActor
public final class CloudKitVoiceConversationSync: VoiceConversationSynchronizing {
    private struct Payload: Codable {
        var history: VoiceConversationRecord
        var owner: UUID?
        var expiresAt: Date
    }

    private let database: CKDatabase
    private let protection: CloudKitCompanionProtection?
    private let owner = UUID()
    private let id = CKRecord.ID(
        recordName: "voiceConversation.current",
        zoneID: CKRecordZone.ID(zoneName: CompanionZone.state.rawValue),
    )
    private var ownsLease = false

    public init(containerID: String = CompanionSchema.containerID, protection: CloudKitCompanionProtection? = nil) {
        database = CKContainer(identifier: containerID).privateCloudDatabase
        self.protection = protection
    }

    public func acquire(local: VoiceConversationRecord) async throws -> VoiceConversationRecord {
        guard protection != nil else { throw CloudKitCompanionProtection.Failure.pairingRequired }
        for _ in 0 ..< 2 {
            let record = try await readOrCreate()
            var payload = try decode(record) ?? Payload(history: local.bounded, owner: nil, expiresAt: .distantPast)
            guard payload.owner == nil || payload.owner == owner || payload.expiresAt < Date() else {
                throw SyncFailure.inUse
            }
            payload.history = payload.history.mergingLocal(local)
            payload.owner = owner
            payload.expiresAt = Date().addingTimeInterval(35)
            try encode(payload, into: record)
            do {
                try await save(record)
                ownsLease = true
                return payload.history
            } catch let error as CKError where error.code == .serverRecordChanged { continue }
        }
        throw SyncFailure.inUse
    }

    public func update(_ history: VoiceConversationRecord) async throws {
        guard ownsLease else { throw SyncFailure.lost }
        let record = try await database.record(for: id)
        guard var payload = try decode(record), payload.owner == owner,
              payload.history.conversationID == history.conversationID else { throw SyncFailure.lost }
        payload.history = history.bounded
        payload.expiresAt = Date().addingTimeInterval(35)
        try encode(payload, into: record)
        try await save(record)
    }

    public func release(_ history: VoiceConversationRecord) async {
        guard ownsLease else { return }
        ownsLease = false
        do {
            let record = try await database.record(for: id)
            guard var payload = try decode(record), payload.owner == owner else { return }
            payload.history = history.bounded
            payload.owner = nil
            payload.expiresAt = .distantPast
            try encode(payload, into: record)
            try await save(record)
        } catch { /* The bounded lease expires; never overwrite another device's new ownership. */ }
    }

    private func readOrCreate() async throws -> CKRecord {
        do { return try await database.record(for: id) }
        catch let error as CKError where error.code == .unknownItem { return CKRecord(
            recordType: CompanionSchema.recordType,
            recordID: id,
        ) }
    }

    private func decode(_ record: CKRecord) throws -> Payload? {
        guard record.recordType == CompanionSchema.recordType, record.recordID == id else {
            throw CloudKitCompanionProtection.Failure.invalidRecord
        }
        guard record.encryptedValues["payload"] != nil else {
            guard record.recordChangeTag == nil, record.allKeys().isEmpty,
                  record.encryptedValues.allKeys().isEmpty else {
                throw CloudKitCompanionProtection.Failure.invalidRecord
            }
            return nil
        }
        let opened = try CloudKitCompanionTransport.openedPayload(record, protection: protection)
        return try JSONDecoder().decode(Payload.self, from: opened.payload)
    }

    private func encode(_ payload: Payload, into record: CKRecord) throws {
        let data = try JSONEncoder().encode(payload)
        guard let protection else { throw CloudKitCompanionProtection.Failure.pairingRequired }
        guard record.recordID == id else { throw CloudKitCompanionProtection.Failure.invalidRecord }
        record["kind"] = "voiceConversation" as CKRecordValue
        record["schemaVersion"] = CompanionSchema.version as CKRecordValue
        record["updatedAt"] = Date() as CKRecordValue
        try CloudKitCompanionTransport.protectPayload(data, in: record, protection: protection)
    }

    private func save(_ record: CKRecord) async throws {
        guard let protection else { throw CloudKitCompanionProtection.Failure.pairingRequired }
        try protection.validateMutation()
        let (results, _) = try await database.modifyRecords(
            saving: [record],
            deleting: [],
            savePolicy: .ifServerRecordUnchanged,
            atomically: true,
        )
        guard let result = results[id] else { throw SyncFailure.lost }
        _ = try result.get()
    }

    private enum SyncFailure: LocalizedError {
        case inUse, lost
        var errorDescription: String? {
            switch self {
            case .inUse: "Das Gespräch läuft auf einem anderen Gerät. Bitte dort beenden und hier fortsetzen."
            case .lost: "Der gemeinsame Gesprächsstand konnte nicht sicher übernommen werden."
            }
        }
    }
}
