import CloudKit
import CompanionAPI
import Foundation

public extension CloudKitCompanionTransport {
    func currentAlerts(knownRecordNames: Set<String>) async throws -> CompanionChanges {
        guard knownRecordNames.count <= CompanionAlertSnapshotError.maximumRecordNames,
              knownRecordNames.allSatisfy({ name in
                  name.utf8.count <= 512
                      && ((name.hasPrefix("question.") && name.count > "question.".count)
                          || (name.hasPrefix("milestone.") && name.count > "milestone.".count))
              }) else { throw CompanionAlertSnapshotError.invalidRecordNames }
        let ids = knownRecordNames.sorted().map { CKRecord.ID(recordName: $0, zoneID: Self.zoneID(.alerts)) }
        var items: [CompanionEnvelope] = []
        var deleted: [String] = []
        for start in stride(from: 0, to: ids.count, by: 200) {
            let batch = Array(ids[start ..< min(start + 200, ids.count)])
            let results = try await database.records(for: batch)
            guard results.count == batch.count else { throw CompanionAlertSnapshotError.incomplete }
            for id in batch {
                guard let result = results[id] else { throw CompanionAlertSnapshotError.incomplete }
                switch result {
                case let .success(record):
                    try items.append(openCurrentAlert(record, expectedID: id))
                case let .failure(error):
                    guard let cloudError = error as? CKError, cloudError.code == .unknownItem else { throw error }
                    deleted.append(id.recordName)
                }
            }
        }
        return CompanionChanges(items: items, deletedRecordNames: deleted, token: nil)
    }
}

extension CloudKitCompanionTransport {
    /// Current-record authority is established before opening the protected content; missing is
    /// confirmed only by CK unknownItem in currentAlerts, never by failed authentication.
    func openCurrentAlert(_ record: CKRecord, expectedID: CKRecord.ID) throws -> CompanionEnvelope {
        guard record.recordID == expectedID, let item = Self.envelope(record),
              item.recordName == expectedID.recordName, item.kind.zone == .alerts else {
            throw CompanionAlertSnapshotError.incomplete
        }
        let opened = try Self.openedPayload(record, protection: contentProtection)
        return .init(
            kind: item.kind,
            id: item.id,
            schemaVersion: CompanionSchema.version,
            updatedAt: item.updatedAt,
            payload: opened.payload,
            origin: opened.origin,
        )
    }
}
