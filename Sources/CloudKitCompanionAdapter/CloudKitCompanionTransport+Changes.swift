import CloudKit
import CompanionAPI
import CompanionSecurity
import Foundation
import OSLog

extension CloudKitCompanionTransport {
    typealias ZoneChanges = (items: [CompanionEnvelope], deleted: [String], token: CKServerChangeToken?)
    typealias ChangePage = (
        records: [Result<CKRecord, any Error>],
        deleted: [String], token: CKServerChangeToken?, moreComing: Bool,
    )

    private static let receiveLog = Logger(
        subsystem: "de.exampleorg.TerminalCockpit", category: "companion-receive",
    )

    func zoneChanges(_ zoneID: CKRecordZone.ID, since token: CKServerChangeToken?) async throws -> ZoneChanges {
        try await readChanges(zoneID, since: token) { current in
            let page = try await self.withCloudKitDeadline { database in
                try await database.recordZoneChanges(inZoneWith: zoneID, since: current)
            }
            return (
                page.modificationResultsByID.values.map { $0.map(\.record) },
                page.deletions.map(\.recordID.recordName),
                page.changeToken,
                page.moreComing,
            )
        }
    }

    private static let maximumChangePages = 100

    func readChanges(
        _ zoneID: CKRecordZone.ID, since token: CKServerChangeToken?,
        fetch: (CKServerChangeToken?) async throws -> ChangePage,
    ) async throws -> ZoneChanges {
        var current = token
        var items: [CompanionEnvelope] = []
        var deleted: [String] = []
        var consecutiveUnchangedEmpty = 0
        for _ in 0 ..< Self.maximumChangePages {
            let result = try await fetch(current)
            // CloudKit operation/per-record failures retain the caller's token for a later retry.
            for entry in result.records {
                let record = try entry.get()
                if let item = try receivedEnvelope(record, in: zoneID) {
                    items.append(item)
                }
            }
            deleted += result.deleted
            let emptyMore = result.moreComing && result.records.isEmpty && result.deleted.isEmpty
            if emptyMore, Self.tokensEqual(current, result.token) {
                consecutiveUnchangedEmpty += 1
            } else {
                consecutiveUnchangedEmpty = 0
            }
            let stuckMore = emptyMore && (current != nil && Self.tokensEqual(current, result.token)
                || consecutiveUnchangedEmpty >= 2)
            current = result.token
            if !result.moreComing || stuckMore {
                return (items, deleted, current)
            }
        }
        return (items, deleted, current)
    }

    static func tokensEqual(_ lhs: CKServerChangeToken?, _ rhs: CKServerChangeToken?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (left?, right?): left === right || left.isEqual(right)
        default: false
        }
    }

    func receivedEnvelope(_ record: CKRecord, in zoneID: CKRecordZone.ID) throws -> CompanionEnvelope? {
        do {
            guard record.recordID.zoneID == zoneID else { throw CloudKitCompanionProtection.Failure.invalidRecord }
            if let version = record["schemaVersion"] as? Int,
               version != CompanionSchema.version, version != CompanionSchema.protectedRecordVersion {
                throw CloudKitCompanionProtection.Failure.unsupportedVersion
            }
            guard let envelope = Self.envelope(record) else { throw CloudKitCompanionProtection.Failure.invalidRecord }
            if envelope.schemaVersion == CompanionSchema.version,
               envelope.kind == .command || envelope.kind == .voiceRequest {
                return nil
            }
            let opened = try Self.openedPayload(record, protection: contentProtection)
            return CompanionEnvelope(
                kind: envelope.kind, id: envelope.id, schemaVersion: CompanionSchema.version,
                updatedAt: envelope.updatedAt, payload: opened.payload, origin: opened.origin,
            )
        } catch {
            // A retained expired/foreign packet must not poison every newer request in the zone.
            // Skip only packet-local refusals; pairing/Keychain/registry and CloudKit errors still fail closed.
            guard zoneID == Self.zoneID(.phone), Self.isRejectedPacket(error) else { throw error }
            // The codec also reports future clock skew as expired: keep fresh records retryable.
            if error as? CompanionSecurityFailure == .expired {
                guard let updated = record["updatedAt"] as? Date,
                      updated <= Date().addingTimeInterval(-CompanionCommand.lifetime) else { throw error }
            }
            let reason = (error as? CompanionSecurityFailure).map { String(describing: $0) }
                ?? (error as? CloudKitCompanionProtection.Failure).map { String(describing: $0) }
                ?? "invalidPayload"
            let name = record.recordID.recordName
            Self.receiveLog
                .notice(
                    "phone retained: \(name, privacy: .private(mask: .hash)), \(reason, privacy: .public)",
                )
            return nil
        }
    }

    static func isRejectedPacket(_ error: any Error) -> Bool {
        if let failure = error as? CloudKitCompanionProtection.Failure {
            switch failure {
            case .invalidRecord, .oversized, .invalidProtectedPacket, .unsupportedVersion: return true
            case .pairingRequired, .retentionRequired: return false
            }
        }
        if let failure = error as? CompanionSecurityFailure {
            switch failure {
            case .malformed, .unsupportedVersion, .oversized, .wrongRoute, .wrongPeer, .wrongEpoch,
                 .expired, .authenticationFailed: return true
            case .keyUnavailable, .keyConflict, .invalidKey: return false
            }
        }
        return false
    }
}
