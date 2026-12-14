import CloudKitCompanionAdapter
import CompanionAPI
import Foundation

extension CompanionSync {
    /// The silent push of the receipts zone, or a command that waits: read it with the next refresh.
    func requestReceipts() {
        receiptsDue = true
    }

    /// What the direct lane brought (ADR 0064, point 8), applied like a read of those zones. iCloud is
    /// not asked and notifications are not reconciled: the regular refresh keeps doing both.
    func readLane(_ zones: Set<CompanionZone>, revision: UUID) async {
        await waitForCache()
        (transport as? CompanionLaneTransport)?.remember(Array(envelopes.values))
        for zone in [CompanionZone.state, .receipts] where zones.contains(zone) {
            guard await (try? read(zone, revision: revision)) == true else { return }
        }
        await onApplied?()
    }
}
