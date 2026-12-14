import Darwin
import Foundation

public extension DelegationInbox {
    /// Whether `close_stalled` may close this receipt: listed as stalled for lack of a result, never one
    /// still on its way to a start (`received`, `approved`) and never one with a report.
    static func closesStall(_ receipt: ExternalDelegationReceipt, now: Date = Date()) -> Bool {
        receipt.report == nil && [.started, .ended, .unknown, .failedStart].contains(receipt.state)
            && receipt.stallReason(now: now) != nil
    }

    /// Closes a delegation without a result with the caller's reason (#75): a `started` one, whose worker no
    /// longer runs (the app checks that before), becomes `ended`; `ended`, `unknown` and `failed_start` keep
    /// their state and its meaning. The delegation leaves `stalled_delegations` until its receipt changes
    /// again, and a worker that reports later still records its report. Nil when it no longer qualifies.
    /// Read and written under the report writer lock, where the app records a report on its receipt: a
    /// report recorded meanwhile is never overwritten by the closure. A lock held by a report's commit (for
    /// milliseconds) is waited for briefly; off the main actor only.
    func closeStall(id: String, reason: String, now: Date = Date()) -> ExternalDelegationReceipt? {
        for _ in 0 ..< 3 {
            do {
                return try closeStallLocked(id: id, reason: reason, now: now)
            } catch OrchestratorMessageError.busy {
                usleep(50000)
            } catch {
                return nil
            }
        }
        return nil
    }

    private func closeStallLocked(id: String, reason: String, now: Date) throws -> ExternalDelegationReceipt? {
        try withReportWriterLock { () -> ExternalDelegationReceipt? in
            guard var receipt = externalReceipt(id: id), Self.closesStall(receipt, now: now) else { return nil }
            let closure = ExternalDelegationReceipt.redactedSummary(reason)
            if receipt.state == .started {
                receipt.state = .ended
                receipt.reason = "Ohne Ergebnis abgeschlossen: " + closure
                receipt.attention = nil
            }
            receipt.stallClosure = closure
            receipt.stallClosedAt = now
            receipt.updatedAt = now
            try save(receipt)
            return receipt
        }
    }
}
