import CockpitInboxFeature
import CoreDomain
import Foundation

/// One pass per issue (TC#247): an issue in an open pass goes into no second one, and a crash between receipt
/// and ledger reuses its open attempt instead of writing a second request.
extension CockpitBoardIntakeRun {
    /// TC#247: issues of a pass still open go into no second one, whatever `retryAfter`, another composition (a new
    /// attempt ID) or a listing that briefly lacked them (`recording` drops their `dispatched`) says. Open is a
    /// pass whose receipt is not closed (`isOpen`), within the ledger's `retention`, after which the lead events
    /// drop the pass anyway; without `receipt` every recorded pass within it counts as open. An issue the open pass
    /// transferred to another repository is held under its old reference only.
    static func held(
        by ledger: Ledger, now: Date, receipt: ((String) -> ExternalDelegationReceipt?)?,
    ) -> Set<String> {
        let open = ledger.passes.filter { id, pass in
            guard now.timeIntervalSince(pass.submittedAt) < CockpitBoardIntakeLeadEvents.retention else { return false }
            guard let receipt else { return true }
            return receipt(id).map(isOpen) ?? false
        }
        return Set(open.values.flatMap { $0.issues.map(\.text) })
    }

    /// Queued or running: neither finished, declined, ended nor failed to start.
    static func isOpen(_ receipt: ExternalDelegationReceipt) -> Bool {
        ![.declined, .reported, .ended, .failedStart].contains(receipt.state)
    }

    /// The first attempt ID of this batch that is free or still open: an open pass (queued or running) is
    /// reused, so a crash before the ledger was written starts nothing twice; a finished, declined or failed
    /// one lets the batch go again. Nil once `maxAttempts` IDs are used up.
    static func attemptID(for batch: [BoardItem], inbox: DelegationInbox) -> String? {
        let base = delegationID(for: batch)
        return ([base] + (1 ... maxAttempts).map { "\(base)-\($0)" }).first { id in
            guard let receipt = inbox.externalReceipt(id: id) else { return true }
            return isOpen(receipt)
        }
    }
}
