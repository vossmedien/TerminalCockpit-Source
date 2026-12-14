import CloudKit
import CompanionAPI
import CryptoKit
import Foundation

/// Actual transport identity supplied to a reviewed AEAD codec, before any JSON decoding.
/// Both heartbeat copies have separate contexts because their actual zones differ.
public struct CloudKitCompanionRecordContext: Sendable {
    public let kind: String
    public let itemID: String
    public let recordName: String
    public let zoneName: String
    public let zoneOwner: String
    public let contentVersion: Int
    public let updatedAt: Date
}

/// Injected by the composition root from its confirmed, revocable pairing registry.
/// No keys, handshake decisions, plaintext write fallback, or effect authority live here.
public struct CloudKitCompanionProtection: Sendable {
    public struct Opened: Sendable {
        public let payload: Data
        public let authentication: CompanionPayloadAuthentication

        public init(payload: Data, authentication: CompanionPayloadAuthentication) {
            self.payload = payload
            self.authentication = authentication
        }
    }

    public enum Failure: Error, Sendable {
        case pairingRequired, invalidRecord, oversized, invalidProtectedPacket, retentionRequired, unsupportedVersion
    }

    let validateMutation: @Sendable () throws -> Void
    let seal: @Sendable (Data, CloudKitCompanionRecordContext) throws -> Data
    let open: @Sendable (Data, CloudKitCompanionRecordContext) throws -> Opened

    public init(
        seal: @escaping @Sendable (Data, CloudKitCompanionRecordContext) throws -> Data,
        open: @escaping @Sendable (Data, CloudKitCompanionRecordContext) throws -> Opened,
        validateMutation: @escaping @Sendable () throws -> Void = {
            throw Failure.pairingRequired
        },
    ) {
        self.seal = seal
        self.open = open
        self.validateMutation = validateMutation
    }
}

/// The Mac's heartbeat changes every minute. In the state zone, whose silent subscription wakes the
/// iPhone, it spent the few background pushes iOS grants an app, so a question answered on the Mac
/// stayed on the phone until the app was opened (audit 30.09.2026). It lives in a zone of its own
/// without subscription; reading the state zone reads it along under one token, so neither app
/// sees a difference.
///
/// A phone of an earlier version reads only the state zone: without a heartbeat there it showed the
/// Mac as offline and refused every voice turn. The Mac therefore still writes a copy there, under
/// the same record name (`records`), until every phone reads the heartbeat's zone. That copy is only
/// left to go stale, never deleted: a phone of this version reads both zones, and the removal of one
/// copy would take the other along.
extension CloudKitCompanionTransport {
    static let pulseZoneName = "CompanionPulse"

    static var pulseZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: pulseZoneName)
    }

    static func zoneID(for kind: CompanionItemKind) -> CKRecordZone.ID {
        kind == .heartbeat ? pulseZoneID : zoneID(kind.zone)
    }

    /// The records of a save: the heartbeat once in its own zone and once, for earlier phones, in
    /// the state zone.
    static func records(_ items: [CompanionEnvelope]) -> [CKRecord] {
        items.flatMap { item in
            item.kind == .heartbeat ? [record(item), record(item, in: zoneID(.state))] : [record(item)]
        }
    }

    func protectedRecords(_ items: [CompanionEnvelope]) throws -> [CKRecord] {
        guard !items.isEmpty else { return [] }
        guard let contentProtection else { throw CloudKitCompanionProtection.Failure.pairingRequired }
        guard items.allSatisfy({ item in
            let request = item.kind == .command || item.kind == .voiceRequest
            return item.schemaVersion == CompanionSchema.version && item.hasValidIdentity
                && (!request || item.origin == .locallyEncoded)
        }) else { throw CloudKitCompanionProtection.Failure.invalidRecord }
        return try Self.records(items).map { record in
            guard let envelope = Self.envelope(record), envelope.schemaVersion == CompanionSchema.version else {
                throw CloudKitCompanionProtection.Failure.invalidRecord
            }
            try Self.protectPayload(envelope.payload, in: record, protection: contentProtection)
            return record
        }
    }

    static func protectPayload(
        _ data: Data, in record: CKRecord, protection: CloudKitCompanionProtection,
    ) throws {
        guard data.count <= CompanionEnvelope.maximumPayloadBytes else {
            throw CloudKitCompanionProtection.Failure.oversized
        }
        let sealed = try protection.seal(data, context(record))
        guard sealed.count <= CompanionEnvelope.maximumPayloadBytes else {
            throw CloudKitCompanionProtection.Failure.oversized
        }
        guard sealed.starts(with: Data("TCPSEC01".utf8)) else {
            throw CloudKitCompanionProtection.Failure.invalidProtectedPacket
        }
        record["schemaVersion"] = CompanionSchema.protectedRecordVersion as CKRecordValue
        record.encryptedValues["payload"] = sealed as CKRecordValue
    }

    static func openedPayload(
        _ record: CKRecord, protection: CloudKitCompanionProtection?,
    ) throws -> (payload: Data, origin: CompanionPayloadOrigin) {
        let context = try context(record)
        guard let data = record.encryptedValues["payload"] as? Data else {
            throw CloudKitCompanionProtection.Failure.invalidRecord
        }
        guard data.count <= CompanionEnvelope.maximumPayloadBytes else {
            throw CloudKitCompanionProtection.Failure.oversized
        }
        if record["schemaVersion"] as? Int == CompanionSchema.version {
            guard context.kind != "command", context.kind != "voiceRequest",
                  !data.starts(with: Data("TCPSEC01".utf8)) else {
                throw CloudKitCompanionProtection.Failure.invalidProtectedPacket
            }
            return (data, .legacyRecord)
        }
        guard let protection else { throw CloudKitCompanionProtection.Failure.pairingRequired }
        guard data.starts(with: Data("TCPSEC01".utf8)) else {
            throw CloudKitCompanionProtection.Failure.invalidProtectedPacket
        }
        let opened = try protection.open(data, context)
        guard opened.payload.count <= CompanionEnvelope.maximumPayloadBytes else {
            throw CloudKitCompanionProtection.Failure.oversized
        }
        guard opened.authentication.payloadDigest == Data(SHA256.hash(data: opened.payload)) else {
            throw CloudKitCompanionProtection.Failure.invalidProtectedPacket
        }
        return (opened.payload, .authenticated(opened.authentication))
    }

    static func context(_ record: CKRecord) throws -> CloudKitCompanionRecordContext {
        guard record.recordType == CompanionSchema.recordType,
              let kind = record["kind"] as? String,
              let version = record["schemaVersion"] as? Int,
              version == CompanionSchema.version || version == CompanionSchema.protectedRecordVersion,
              let updatedAt = record["updatedAt"] as? Date,
              updatedAt.timeIntervalSince1970.isFinite, updatedAt.timeIntervalSince1970 >= 0 else {
            throw CloudKitCompanionProtection.Failure.invalidRecord
        }
        let name = record.recordID.recordName
        let prefix = "\(kind)."
        guard name.hasPrefix(prefix) else { throw CloudKitCompanionProtection.Failure.invalidRecord }
        let itemID = String(name.dropFirst(prefix.count))
        let zone = record.recordID.zoneID
        if let known = CompanionItemKind(rawValue: kind) {
            let check = CompanionEnvelope(
                kind: known,
                id: itemID,
                schemaVersion: 1,
                updatedAt: updatedAt,
                payload: Data(),
            )
            guard check.hasValidIdentity, validZone(zone, for: known) else {
                throw CloudKitCompanionProtection.Failure.invalidRecord
            }
        } else {
            guard kind == "voiceConversation", itemID == "current", zone == zoneID(.state) else {
                throw CloudKitCompanionProtection.Failure.invalidRecord
            }
        }
        return CloudKitCompanionRecordContext(
            kind: kind, itemID: itemID, recordName: name, zoneName: zone.zoneName, zoneOwner: zone.ownerName,
            contentVersion: CompanionSchema.version, updatedAt: updatedAt,
        )
    }

    static func validZone(_ zone: CKRecordZone.ID, for kind: CompanionItemKind) -> Bool {
        zone == zoneID(kind.zone) || (kind == .heartbeat && zone == pulseZoneID)
    }

    static func validRecordName(_ name: String, in zone: CompanionZone) -> Bool {
        guard let dot = name.firstIndex(of: "."),
              let kind = CompanionItemKind(rawValue: String(name[..<dot])), kind.zone == zone else { return false }
        return CompanionEnvelope(
            kind: kind, id: String(name[name.index(after: dot)...]), schemaVersion: 1, updatedAt: .now, payload: Data(),
        ).hasValidIdentity
    }

    /// A zone nobody made yet reads as `empty` instead of failing the whole refresh.
    static func readingMissingZoneAsEmpty<Changes>(
        _ empty: Changes, _ read: () async throws -> Changes,
    ) async throws -> Changes {
        do {
            return try await read()
        } catch let error as CKError where error.code == .zoneNotFound {
            return empty
        }
    }

    /// Record names start with their kind (`CompanionEnvelope.recordName`).
    static func zoneID(forRecordName name: String, in zone: CompanionZone) -> CKRecordZone.ID {
        zone == .state && name.hasPrefix("\(CompanionItemKind.heartbeat.rawValue).") ? pulseZoneID : zoneID(zone)
    }

    /// Updates and removals of the items that rang: content-available only, never a banner.
    static func closedItemsSubscription(in zone: CompanionZone) -> CKSubscription {
        let query = CKQuerySubscription(
            recordType: CompanionSchema.recordType, predicate: everyItem,
            subscriptionID: closedItemsSubscriptionID(zone), options: [.firesOnRecordUpdate, .firesOnRecordDeletion],
        )
        query.zoneID = zoneID(zone)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        query.notificationInfo = info
        return query
    }

    static func closedItemsSubscriptionID(_ zone: CompanionZone) -> String {
        "companion.silent.changed.\(zone.rawValue)"
    }

    /// The change tokens of the state zone and the heartbeat's zone, stored as one. A token of an
    /// earlier version is the state zone's alone; the heartbeat's zone is then read from the start.
    struct StateTokens: Codable, Equatable {
        private(set) var format = 2
        var state: Data?
        var pulse: Data?

        init(state: Data?, pulse: Data?) {
            self.state = state
            self.pulse = pulse
        }

        static func decode(_ data: Data?) -> StateTokens {
            guard let data else { return .init(state: nil, pulse: nil) }
            if let tokens = try? PropertyListDecoder().decode(StateTokens.self, from: data), tokens.format == 2 {
                return tokens
            }
            return .init(state: data, pulse: nil)
        }

        var encoded: Data? {
            guard state != nil || pulse != nil else { return nil }
            return try? PropertyListEncoder().encode(self)
        }
    }
}
