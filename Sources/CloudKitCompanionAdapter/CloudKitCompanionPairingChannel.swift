import CloudKit
import CompanionAPI
import CryptoKit
import Foundation

/// `CompanionPairingChannel` in its own private zone (ADR 0036), using the existing record type and
/// fields, so no schema deployment, query index or subscription is needed: both pairing sheets
/// read the zone while they are open. Records hold public pairing bytes only and are removed after
/// each attempt; anything older than `retention` by server time is pruned on read. A record's name
/// carries a hash of its bytes and is only ever created, never overwritten, so a channel writer can
/// add candidates but not replace another device's message.
public final class CloudKitCompanionPairingChannel: CompanionPairingChannel {
    static let zoneName = "CompanionPairing"
    static let schemaVersion = 20
    static let maximumBytes = 512
    static let retention: TimeInterval = 10 * 60

    private let containerID: String

    public init(containerID: String = CompanionSchema.containerID) {
        self.containerID = containerID
    }

    private var database: CKDatabase {
        CKContainer(identifier: containerID).privateCloudDatabase
    }

    static var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    }

    public func post(_ post: CompanionPairingPost) async throws {
        let record = try Self.record(post)
        let (zones, _) = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zoneID)], deleting: [])
        for (_, result) in zones {
            _ = try result.get()
        }
        let (results, _) = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true,
        )
        for (_, result) in results {
            _ = try result.get()
        }
    }

    public func posts() async throws -> [CompanionPairingPost] {
        let records: [CKRecord]
        do {
            records = try await allRecords()
        } catch let error as CKError where error.code == .zoneNotFound {
            return []
        }
        let now = Date()
        let isCurrent = { (record: CKRecord) in
            Self.post(record) != nil && now.timeIntervalSince(Self.serverTime(record)) <= Self.retention
        }
        try await delete(records.filter { !isCurrent($0) }.map(\.recordID))
        return records.filter(isCurrent)
            .sorted { Self.serverTime($0) < Self.serverTime($1) }
            .compactMap(Self.post)
    }

    public func clear(pairID: UUID) async throws {
        let prefix = "pairing.\(pairID.uuidString)."
        do {
            try await delete(allRecords().map(\.recordID).filter { $0.recordName.hasPrefix(prefix) })
        } catch let error as CKError where error.code == .zoneNotFound {
            return
        }
    }

    public func clearAll() async throws {
        do {
            try await delete(allRecords().map(\.recordID))
        } catch let error as CKError where error.code == .zoneNotFound {
            return
        }
    }

    private func allRecords() async throws -> [CKRecord] {
        var records: [CKRecord] = []
        var token: CKServerChangeToken?
        var more = true
        while more {
            let result = try await database.recordZoneChanges(inZoneWith: Self.zoneID, since: token)
            for (_, modification) in result.modificationResultsByID {
                if let record = try? modification.get().record {
                    records.append(record)
                }
            }
            token = result.changeToken
            more = result.moreComing
        }
        return records
    }

    private func delete(_ ids: [CKRecord.ID]) async throws {
        guard !ids.isEmpty else { return }
        let (_, results) = try await database.modifyRecords(saving: [], deleting: ids, atomically: false)
        for (_, result) in results {
            if case let .failure(error as CKError) = result, error.code == .unknownItem || error.code == .zoneNotFound {
                continue
            }
            _ = try result.get()
        }
    }

    /// `pairing.<pairID>.<step>.<first 16 bytes of SHA-256(bytes) in hex>`.
    static func recordID(pairID: UUID, step: CompanionPairingStep, bytes: Data) -> CKRecord.ID {
        let hash = SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
        return CKRecord.ID(recordName: "pairing.\(pairID.uuidString).\(step.rawValue).\(hash)", zoneID: zoneID)
    }

    /// The server's creation time; the sender's own time only for a record not yet saved.
    static func serverTime(_ record: CKRecord) -> Date {
        record.creationDate ?? (record["updatedAt"] as? Date) ?? .distantPast
    }

    static func record(_ post: CompanionPairingPost) throws -> CKRecord {
        guard !post.bytes.isEmpty, post.bytes.count <= maximumBytes else {
            throw CloudKitCompanionProtection.Failure.oversized
        }
        let record = CKRecord(
            recordType: CompanionSchema.recordType,
            recordID: recordID(pairID: post.pairID, step: post.step, bytes: post.bytes),
        )
        record["kind"] = "pairing.\(post.step.rawValue)" as CKRecordValue
        record["schemaVersion"] = schemaVersion as CKRecordValue
        record["updatedAt"] = post.postedAt as CKRecordValue
        record.encryptedValues["payload"] = post.bytes as CKRecordValue
        return record
    }

    /// Only a record whose name, kind, version and size agree is a pairing post.
    static func post(_ record: CKRecord) -> CompanionPairingPost? {
        let parts = record.recordID.recordName.split(separator: ".", omittingEmptySubsequences: false)
        guard record.recordType == CompanionSchema.recordType, record.recordID.zoneID == zoneID,
              parts.count == 4, parts[0] == "pairing",
              let pairID = UUID(uuidString: String(parts[1])),
              let step = CompanionPairingStep(rawValue: String(parts[2])),
              record["kind"] as? String == "pairing.\(step.rawValue)",
              record["schemaVersion"] as? Int == schemaVersion,
              let postedAt = record["updatedAt"] as? Date,
              let bytes = record.encryptedValues["payload"] as? Data,
              !bytes.isEmpty, bytes.count <= maximumBytes,
              record.recordID == recordID(pairID: pairID, step: step, bytes: bytes)
        else { return nil }
        return CompanionPairingPost(pairID: pairID, step: step, bytes: bytes, postedAt: postedAt)
    }
}
