import CoreDomain
import Darwin
import Foundation

/// TC#243 (224-A): a lead hands a delegation's work to a new one (`continues`, or the same board ticket of the
/// same lead outside a shared plan, decided in `Sources/AppShell/CockpitDelegationSupersede.swift`). The old
/// delegation ends as superseded: `supersededBy` on its receipt and exactly one abort report "Ersetzt durch
/// <neu>" through the normal report path to its one acceptor. Its worktree is never touched here.
public extension DelegationInbox {
    /// The abort report. It carries the stop mark, so a late original report of the replaced worker still
    /// records on the receipt (TC#55); `supersededBy` stays.
    static func supersedeReport(id: String, by successor: String, reason: String) -> DelegationReport {
        DelegationReport(
            delegationID: id,
            summary: "Ersetzt durch \(successor) (\(reason)): Der Lead hat den Auftrag neu vergeben"
                + ExternalDelegationReceipt.stopEndMark
                + " Branch und Worktree bleiben unangetastet; kein Wiederanlauf setzt diesen Auftrag fort.",
            outcome: .cancelled,
            nextStep: "Nichts neu starten: \(successor) führt die Arbeit fort.",
        )
    }

    /// Marks delegation `id` as replaced by `successor` and writes its one abort report. Nil when it is not
    /// replaced: unknown, itself, never started (`declined`, `forwarded`) or finished with an original report,
    /// recorded or still waiting for intake, which stays untouched. A receipt already superseded comes back
    /// unchanged; a stop's end report already there is the one abort report and only the mark is added.
    /// Read and written under the report writer lock, as `closeStall`: a report the worker writes meanwhile
    /// is never overwritten. A lock held by a report's commit is waited for briefly; off the main actor only.
    func supersede(id: String, by successor: String, reason: String, now: Date = Date()) -> ExternalDelegationReceipt? {
        guard id != successor, ExternalDelegationReceipt.isValidID(id), ExternalDelegationReceipt.isValidID(successor)
        else { return nil }
        for _ in 0 ..< 3 {
            do {
                return try supersedeLocked(id: id, by: successor, reason: reason, now: now)
            } catch OrchestratorMessageError.busy {
                usleep(50000)
            } catch {
                return nil
            }
        }
        return nil
    }

    private func supersedeLocked(
        id: String, by successor: String, reason: String, now: Date,
    ) throws -> ExternalDelegationReceipt? {
        try withReportWriterLock { () -> ExternalDelegationReceipt? in
            guard var receipt = externalReceipt(id: id) else { return nil }
            guard receipt.supersededBy == nil else { return receipt }
            // #348: a successor that already ended (declined, withdrawn, never started) replaces nothing.
            if let next = externalReceipt(id: successor),
               next.withdrawnAt != nil || [.declined, .ended, .failedStart].contains(next.state) {
                return nil
            }
            guard ![.declined, .forwarded].contains(receipt.state) else { return nil }
            let waiting = pendingReports().map(\.report).filter { $0.delegationID == id }
            let original = receipt.report.map { !$0.isStopEndReport } == true
                || waiting.contains { !ExternalDelegationReceipt.isStopEndReport($0) }
            guard !original else { return nil }
            if receipt.report == nil, waiting.isEmpty {
                let report = Self.supersedeReport(id: id, by: successor, reason: reason)
                try submit(report)
                if receipt.externalAgentID.isEmpty {
                    // A session's receipt records it at once, as a stop's end report (`recordSessionReport`).
                    receipt.record(report, now: now)
                } else {
                    // An agent's acceptor records the report file on its normal path (TC#64).
                    receipt.state = .ended
                    receipt.reason = ExternalDelegationReceipt.redactedSummary(report.summary)
                    receipt.attention = nil
                }
            }
            receipt.supersededBy = successor
            receipt.updatedAt = now
            try save(receipt)
            return receipt
        }
    }
}
