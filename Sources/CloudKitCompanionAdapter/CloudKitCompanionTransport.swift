import CloudKit
import CompanionAPI
import Foundation
import os

/// `CompanionTransport` over the private database of the shared iCloud container. Content only
/// ever sits in `encryptedValues`; the plain fields carry nothing beyond kind, version and time.
public final class CloudKitCompanionTransport: CompanionAlertSnapshotReading {
    private let containerID: String
    let contentProtection: CloudKitCompanionProtection?
    let recordWriteResumeAt = OSAllocatedUnfairLock(initialState: Date.distantPast)
    /// Records this process saw in iCloud: they are read before an update, any other is created.
    let knownRecords = OSAllocatedUnfairLock(initialState: Set<CKRecord.ID>())

    public init(containerID: String = CompanionSchema.containerID, protection: CloudKitCompanionProtection? = nil) {
        self.containerID = containerID
        contentProtection = protection
    }

    private var container: CKContainer {
        CKContainer(identifier: containerID)
    }

    var database: CKDatabase {
        container.privateCloudDatabase
    }

    public func isAccountAvailable() async -> Bool {
        await (try? container.accountStatus()) == .available
    }

    public func prepare(subscriptions: [CompanionSubscription]) async throws {
        guard let contentProtection else { throw CloudKitCompanionProtection.Failure.pairingRequired }
        try contentProtection.validateMutation()
        let zones = (CompanionZone.allCases.map(Self.zoneID) + [Self.pulseZoneID]).map { CKRecordZone(zoneID: $0) }
        let (savedZones, _) = try await withCloudKitDeadline { database in
            try await database.modifyRecordZones(saving: zones, deleting: [])
        }
        for (_, result) in savedZones {
            _ = try result.get()
        }
        let saved = subscriptions.flatMap(Self.subscriptions)
        guard !saved.isEmpty else { return }
        // A retired subscription that is already gone is fine; its deletion result is not checked.
        let retired = subscriptions.flatMap(\.retiredIDs)
        try contentProtection.validateMutation()
        let (savedSubscriptions, _) = try await withCloudKitDeadline { database in
            try await database.modifySubscriptions(saving: saved, deleting: retired)
        }
        for (_, result) in savedSubscriptions {
            _ = try result.get()
        }
    }

    public func save(_ items: [CompanionEnvelope]) async throws {
        try await save(records: sealedRecords(items))
    }

    /// The records a save writes, sealed once: the direct lane sends the same packets first.
    func sealedRecords(_ items: [CompanionEnvelope]) throws -> [CKRecord] {
        if !items.isEmpty {
            try requireRecordWritesReady()
        }
        return try protectedRecords(items)
    }

    func save(records: [CKRecord]) async throws {
        guard !records.isEmpty else { return }
        for batch in stride(from: 0, to: records.count, by: 200)
            .map({ Array(records[$0 ..< min($0 + 200, records.count)]) }) {
            do {
                try await recordMutation {
                    try await Self.saveBatch(batch, known: knownRecords, calls: saveCalls)
                }
            } catch {
                Self.logSaveFailure(error, requested: batch)
                // Apply any outer server backoff in recordMutation before selecting a record cause.
                throw Self.preferredSaveFailure(error)
            }
        }
    }

    /// The state zone is read together with the heartbeat's own zone, under one token.
    public func changes(in zone: CompanionZone, since token: Data?) async throws -> CompanionChanges {
        guard zone == .state else {
            let changes = try await zoneChanges(Self.zoneID(zone), since: token.flatMap(Self.decodeToken))
            return CompanionChanges(
                items: changes.items.sorted { $0.updatedAt < $1.updatedAt }, deletedRecordNames: changes.deleted,
                token: changes.token.flatMap(Self.encodeToken),
            )
        }
        let tokens = StateTokens.decode(token)
        let state = try await zoneChanges(Self.zoneID(.state), since: tokens.state.flatMap(Self.decodeToken))
        let pulseToken = tokens.pulse.flatMap(Self.decodeToken)
        // Missing until a Mac of this version or the phone's own `prepare` makes it: the state zone's
        // changes still count, and the heartbeat's zone is read from its old token next time.
        let none: ZoneChanges = ([], [], pulseToken)
        let pulse = try await Self.readingMissingZoneAsEmpty(none) {
            try await zoneChanges(Self.pulseZoneID, since: pulseToken)
        }
        let combined = StateTokens(
            state: state.token.flatMap(Self.encodeToken), pulse: pulse.token.flatMap(Self.encodeToken),
        )
        // Sorted by time: the Mac's two copies of the heartbeat are alike, and a newer one wins over a
        // stale one an earlier Mac left in the state zone.
        return CompanionChanges(
            items: (state.items + pulse.items).sorted { $0.updatedAt < $1.updatedAt },
            deletedRecordNames: state.deleted + pulse.deleted, token: combined.encoded,
        )
    }

    public func removeZones(_ zones: [CompanionZone]) async throws {
        guard !zones.isEmpty else { return }
        // Disconnect/revocation must retain history; neither a valid key nor re-pairing grants erasure.
        throw CloudKitCompanionProtection.Failure.retentionRequired
    }
}

extension CloudKitCompanionTransport {
    static func zoneID(_ zone: CompanionZone) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zone.rawValue)
    }

    static func record(_ envelope: CompanionEnvelope, in zone: CKRecordZone.ID? = nil) -> CKRecord {
        let id = CKRecord.ID(recordName: envelope.recordName, zoneID: zone ?? zoneID(for: envelope.kind))
        let record = CKRecord(recordType: CompanionSchema.recordType, recordID: id)
        record["kind"] = envelope.kind.rawValue as CKRecordValue
        record["schemaVersion"] = envelope.schemaVersion as CKRecordValue
        record["updatedAt"] = envelope.updatedAt as CKRecordValue
        record.encryptedValues["payload"] = envelope.payload as CKRecordValue
        return record
    }

    /// Reuse fetched records so encrypted writes retain CloudKit's server protection metadata.
    /// Only a confirmed missing record permits creation; a failed or incomplete read never does.
    /// `creating` goes up as new without a read; `.ifServerRecordUnchanged` refuses it if it exists.
    static func recordsForSave(
        _ proposed: [CKRecord], fetched: [CKRecord.ID: Result<CKRecord, Error>],
        creating: Set<CKRecord.ID> = [],
    ) throws -> [CKRecord] {
        try proposed.map { replacement in
            if creating.contains(replacement.recordID), fetched[replacement.recordID] == nil {
                return replacement
            }
            guard let result = fetched[replacement.recordID] else {
                throw CloudKitCompanionProtection.Failure.invalidRecord
            }
            switch result {
            case let .failure(error as CKError) where error.code == .unknownItem:
                return replacement
            case let .failure(error):
                throw error
            case let .success(existing):
                guard existing.recordID == replacement.recordID,
                      existing.recordType == replacement.recordType else {
                    throw CloudKitCompanionProtection.Failure.invalidRecord
                }
                for key in ["kind", "schemaVersion", "updatedAt"] {
                    existing[key] = replacement[key]
                }
                existing.encryptedValues["payload"] = replacement.encryptedValues["payload"]
                return existing
            }
        }
    }

    /// The fields an inventory reads (`storedItems`): what a record is and when it changed.
    static let inventoryKeys: [CKRecord.FieldKey] = ["kind", "schemaVersion", "updatedAt"]

    static func envelope(_ record: CKRecord, inventory: Bool = false) -> CompanionEnvelope? {
        guard record.recordType == CompanionSchema.recordType,
              let kind = (record["kind"] as? String).flatMap(CompanionItemKind.init(rawValue:)),
              let version = record["schemaVersion"] as? Int,
              version == CompanionSchema.version || version == CompanionSchema.protectedRecordVersion,
              let updatedAt = record["updatedAt"] as? Date,
              updatedAt.timeIntervalSince1970.isFinite, updatedAt.timeIntervalSince1970 >= 0,
              let payload = inventory ? Data() : record.encryptedValues["payload"] as? Data,
              payload.count <= CompanionEnvelope.maximumPayloadBytes,
              validZone(record.recordID.zoneID, for: kind)
        else { return nil }
        let prefix = "\(kind.rawValue)."
        let name = record.recordID.recordName
        guard name.hasPrefix(prefix) else { return nil }
        let id = String(name.dropFirst(prefix.count))
        let envelope = CompanionEnvelope(
            kind: kind,
            id: id,
            schemaVersion: version,
            updatedAt: updatedAt,
            payload: payload,
        )
        return envelope.hasValidIdentity ? envelope : nil
    }

    /// A visible push only for a new record: a zone subscription also rang when a question was
    /// removed or rewritten, and the notification service then showed "Eine Session braucht dich".
    /// Removals and rewrites of such items wake the other device silently instead, so a question
    /// answered on the Mac leaves the iPhone's notifications (`closedItemsSubscription`).
    static func subscriptions(_ definition: CompanionSubscription) -> [CKSubscription] {
        guard case .alert = definition else { return [subscription(definition)] }
        return [subscription(definition), closedItemsSubscription(in: definition.zone)]
    }

    /// Matches every item through the queryable `schemaVersion` (every record has 1 or 2). The
    /// production schema indexes no `recordName`, so CloudKit refused a query subscription with
    /// `NSPredicate(value: true)`: "attempting to create a subscription in a production container".
    static var everyItem: NSPredicate {
        NSPredicate(format: "schemaVersion > 0")
    }

    static func subscription(_ definition: CompanionSubscription) -> CKSubscription {
        let subscription: CKSubscription
        if case .alert = definition {
            let query = CKQuerySubscription(
                recordType: CompanionSchema.recordType, predicate: everyItem,
                subscriptionID: definition.id, options: [.firesOnRecordCreation],
            )
            query.zoneID = zoneID(definition.zone)
            subscription = query
        } else {
            subscription = CKRecordZoneSubscription(zoneID: zoneID(definition.zone), subscriptionID: definition.id)
        }
        let info = CKSubscription.NotificationInfo()
        switch definition {
        case .alert:
            info.titleLocalizationKey = "companion.push.title"
            info.alertLocalizationKey = "companion.push.body"
            info.soundName = "default"
            info.shouldSendMutableContent = true
            info.shouldSendContentAvailable = true
        case .silent:
            info.shouldSendContentAvailable = true
        }
        subscription.notificationInfo = info
        return subscription
    }

    static func encodeToken(_ token: CKServerChangeToken) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    static func decodeToken(_ data: Data) -> CKServerChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }
}
