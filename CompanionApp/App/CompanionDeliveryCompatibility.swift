import CompanionAPI
import Foundation

extension TrackedDelivery {
    /// Legacy evidence advances only its original legacy command, never a target the old host cannot represent.
    func reconcilingLegacy(_ old: Self) -> Self {
        guard command.isLegacyStorageCompatible else { return self }
        var merged = self
        merged.dismissed = dismissed || old.dismissed
        if let previous = old.verdict, previous.targetBinding == command.targetBinding,
           previous.receipt == nil, verdict == nil || (
               verdict?.awaitsReconciliation == true && !previous.awaitsReconciliation
           ) {
            merged.verdict = previous
            merged.settledAt = old.settledAt
        }
        if merged.verdict == old.verdict {
            merged.settledAt = merged.settledAt ?? old.settledAt
            merged.notified = notified == true || old.notified == true ? true : notified
            if old.uploadPending == false || old.verdict != nil {
                merged.uploadPending = false
                merged.uploadFailed = old.uploadFailed
            }
        }
        return merged
    }
}
