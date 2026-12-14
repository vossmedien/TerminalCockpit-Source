import CloudKit
import CompanionAPI
import Foundation

extension CloudKitCompanionTransport {
    public func delete(recordNames: [String], in zone: CompanionZone) async throws {
        guard !recordNames.isEmpty else { return }
        guard let contentProtection else { throw CloudKitCompanionProtection.Failure.pairingRequired }
        guard recordNames.allSatisfy({ Self.validRecordName($0, in: zone) }) else {
            throw CloudKitCompanionProtection.Failure.invalidRecord
        }
        let ids = recordNames.map { CKRecord.ID(recordName: $0, zoneID: Self.zoneID(forRecordName: $0, in: zone)) }
        try await deleteBatches(ids) { batch in
            try contentProtection.validateMutation()
            let (_, results) = try await database.modifyRecords(saving: [], deleting: batch, atomically: false)
            for (_, result) in results {
                if case let .failure(error as CKError) = result, error.code == .unknownItem {
                    continue
                }
                _ = try result.get()
            }
        }
    }

    /// Matches save's 200-record ceiling; a smaller server limit is handled by splitting again.
    func deleteBatches(
        _ ids: [CKRecord.ID], operation: ([CKRecord.ID]) async throws -> Void,
    ) async throws {
        for start in stride(from: 0, to: ids.count, by: 200) {
            try await deleteBatch(Array(ids[start ..< min(start + 200, ids.count)]), operation: operation)
        }
    }

    private func deleteBatch(
        _ ids: [CKRecord.ID], operation: ([CKRecord.ID]) async throws -> Void,
    ) async throws {
        do {
            try await recordMutation { try await operation(ids) }
        } catch let error as CKError where error.code == .limitExceeded && ids.count > 1 {
            // CloudKit's operation limit can change; never retry a single rejected record forever.
            let middle = ids.count / 2
            try await deleteBatch(Array(ids[..<middle]), operation: operation)
            try await deleteBatch(Array(ids[middle...]), operation: operation)
        }
    }
}
