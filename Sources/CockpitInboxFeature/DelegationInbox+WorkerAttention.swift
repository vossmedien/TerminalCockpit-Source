import Foundation

public extension DelegationInbox {
    /// A problem the lead must see about a worker that already started (a goal that was not set, a
    /// start that could not be confirmed). It never ends the delegation and never replaces a report;
    /// the same text is written once. The tile shows the same line to the user.
    func noteWorkerAttention(id: String, reason: String) {
        let summary = ExternalDelegationReceipt.redactedSummary(reason)
        guard var receipt = externalReceipt(id: id), receipt.state == .started,
              receipt.attention != summary else { return }
        receipt.attention = summary
        receipt.updatedAt = Date()
        try? save(receipt)
    }

    /// Removes an attention line starting with `prefix` once its cause is gone (TC#421: a hung worker moves again);
    /// any other line stays.
    func clearWorkerAttention(id: String, prefix: String) {
        guard var receipt = externalReceipt(id: id), receipt.attention?.hasPrefix(prefix) == true else { return }
        receipt.attention = nil
        receipt.updatedAt = Date()
        try? save(receipt)
    }
}
