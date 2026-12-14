import Darwin
import Foundation

public extension DelegationInbox {
    /// Whether `close_stalled` may close this receipt: listed as stalled for lack of a result, never one
    /// still on its way to a start (`received`, `approved`) and never one with a report.
    static func closesStall(_ receipt: ExternalDelegationReceipt, now: Date = Date()) -> Bool {
        receipt.report == nil && [.started, .ended, .unknown, .failedStart].contains(receipt.state)
            && receipt.stallReason(now: now) != nil
    }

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
