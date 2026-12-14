import CloudKit
import CompanionAPI
import Foundation

public extension CloudKitCompanionTransport {
    /// Validates orphan metadata without reading peer-sealed payloads at all (empty in the result);
    /// malformed records remain untouched. A whole-zone read from no token walks the zone's entire
    /// history, deletions included: for 490 live records it took 1,300 requests and 22 minutes, one
    /// request every half second (1895/1898, 12.11.2026). Hence the sweep keeps the token (`inventory`).
    func storedItems(in zone: CompanionZone) async throws -> [CompanionEnvelope] {
        try await inventory(in: zone, since: nil).items
    }

    /// The changes since `token`; a token CloudKit no longer honors (`changeTokenExpired`) or that does
    /// not decode starts over and says so with `isComplete`.
    func inventory(in zone: CompanionZone, since token: Data?) async throws -> CompanionInventoryChanges {
        let decoded = token.flatMap(Self.decodeToken)
        do {
            return try await inventoryPages(Self.zoneID(zone), since: decoded)
        } catch let error as CKError where error.code == .changeTokenExpired && decoded != nil {
            return try await inventoryPages(Self.zoneID(zone), since: nil)
        }
    }

    private static let maximumInventoryPages = 100

    private func inventoryPages(
        _ zoneID: CKRecordZone.ID, since start: CKServerChangeToken?,
    ) async throws -> CompanionInventoryChanges {
        var token = start
        var items: [CompanionEnvelope] = []
        var deleted: [String] = []
        var consecutiveUnchangedEmpty = 0
        for _ in 0 ..< Self.maximumInventoryPages {
            let page = try await database.recordZoneChanges(
                inZoneWith: zoneID, since: token, desiredKeys: Self.inventoryKeys,
            )
            for entry in page.modificationResultsByID.values {
                if let envelope = try Self.envelope(entry.get().record, inventory: true) {
                    items.append(envelope)
                }
            }
            deleted += page.deletions.map(\.recordID.recordName)
            let emptyMore = page.moreComing && page.modificationResultsByID.isEmpty && page.deletions.isEmpty
            if emptyMore, Self.tokensEqual(token, page.changeToken) {
                consecutiveUnchangedEmpty += 1
            } else {
                consecutiveUnchangedEmpty = 0
            }
            let stuckMore = emptyMore && (token != nil && Self.tokensEqual(token, page.changeToken)
                || consecutiveUnchangedEmpty >= 2)
            token = page.changeToken
            if !page.moreComing || stuckMore {
                return CompanionInventoryChanges(
                    items: items, deletedRecordNames: deleted, token: token.flatMap(Self.encodeToken),
                    isComplete: start == nil,
                )
            }
        }
        return CompanionInventoryChanges(
            items: items, deletedRecordNames: deleted, token: token.flatMap(Self.encodeToken),
            isComplete: start == nil,
        )
    }
}
