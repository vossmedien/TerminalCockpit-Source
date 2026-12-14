import CockpitInboxFeature
import CoreDomain
import Foundation

extension CockpitLeadHandbackObservation {
    /// The backoff reason of a handback whose last pass ended without error (TC#180).
    static let settled = "settled-without-error"

    /// One consumer pass: `prepare` rebinds a handback and fingerprints what its chain reads, `run` is the chain,
    /// `surface` records a failure for its owner. Only a due handback runs: a new one, a changed fingerprint or head
    /// of its lead's review queue, a native change of its threads, a wake, or the next signal after its wait.
    static func consume(
        _ handbacks: [LeadHandbackReceipt], now: () -> Date = Date.init,
        prepare: @MainActor (LeadHandbackReceipt) -> (receipt: LeadHandbackReceipt, fingerprint: String),
        run: @MainActor (LeadHandbackReceipt) async throws -> Void,
        surface: @MainActor (LeadHandbackReceipt, String) async -> Void,
    ) async {
        // A lead reviews one undecided report at a time (`isNextLeadHandbackReview`): a waiting one moves up when
        // the head of its lead's queue changes, so that head is a fact of every handback of the lead.
        var heads: [SessionID: String] = [:], seen: Set<LeadHandbackRetryBackoff.Key> = []
        for receipt in handbacks where receipt.decision == nil && receipt.attention == nil {
            heads[receipt.lead.identity.sessionID] = heads[receipt.lead.identity.sessionID] ?? receipt.reportDigest
        }
        for handback in handbacks {
            let (receipt, own) = prepare(handback)
            let fingerprint = own + "#" + (heads[receipt.lead.identity.sessionID] ?? "-")
            seen.insert(receipt.retryKey)
            guard retries.isDue(receipt.retryKey, fingerprint: fingerprint, now: now()) else { continue }
            do {
                try await run(receipt)
                if surfacedFailures.removeValue(forKey: receipt.reportDigest) != nil {
                    // Resolved: one more pass may replace the failure with the delivery-owner note.
                    retries.recordSuccess(receipt.retryKey)
                    signal()
                } else {
                    // A pass without error waits like an unchanged failure: clearing the entry re-ran the whole
                    // chain of every waiting handback on each journal or inbox signal (journey 2050: 4–9 %).
                    retries.recordFailure(receipt.retryKey, reason: settled, fingerprint: fingerprint, now: now())
                }
            } catch {
                let reason = String(describing: error)
                retries.recordFailure(receipt.retryKey, reason: reason, fingerprint: fingerprint, now: now())
                await surface(receipt, reason)
            }
        }
        // A handback that is gone keeps no entry.
        for key in retries.entries.keys where !seen.contains(key) {
            retries.recordSuccess(key)
        }
    }
}
