import Darwin
import Foundation

/// TC#400 case B: a delegation whose content is done on the default branch another way (an aborted or still open
/// order, VSMCrawler d5ca1b96/04c9741b) ends as `superseded` with a mandatory proof. It ends like a withdrawal
/// (`declined`, `withdrawnAt`), so the app frees placement claim, ticket binding and intake the same way
/// (`CockpitDelegationWithdrawal`); `supersededProof` keeps what proved it. Unlike a withdrawal it is allowed from
/// every open or reported state. The proof is checked by the caller before (`IntegratedRevision` for a commit,
/// `ticketLink` for a ticket); this file only writes it. Ceiling: a worker tile that still runs is not stopped
/// here; its lead stops it (`cockpit_session_stop`), and its late report no longer changes the receipt.
public extension DelegationInbox {
    /// Who may end it: the requesting tile itself, or for a delegation without a requesting tile (a board start,
    /// an agent's order its lead decides) the current lead of the receipt's project. An agent that keeps the
    /// acceptance (`requesterAccepts`) ends its own order.
    static func mayEndSuperseded(
        _ receipt: ExternalDelegationReceipt, caller: String, leadProject: String?,
    ) -> Bool {
        if let requester = receipt.requesterSessionID {
            return requester.caseInsensitiveCompare(caller) == .orderedSame
        }
        guard receipt.requesterAccepts != true, let leadProject, let project = receipt.projectID else { return false }
        return project.caseInsensitiveCompare(leadProject) == .orderedSame
    }

    /// A GitHub issue or pull request link, or `owner/repo#N`; the normalized link, nil otherwise.
    static func ticketLink(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = #"^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/(issues|pull)/[1-9][0-9]{0,6}$"#
        let short = #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[1-9][0-9]{0,6}$"#
        guard value.range(of: link, options: .regularExpression) != nil
            || value.range(of: short, options: .regularExpression) != nil else { return nil }
        return value
    }

    static let supersededReasonPrefix = "Anderweitig erledigt (superseded): "

    /// Ends delegation `id` as superseded with `proof`; under the report writer lock, as `withdraw`.
    func endSuperseded(
        id: String, reason: String?, proof: String, caller: String, leadProject: String?, now: Date = Date(),
    ) throws -> DelegationWithdrawal {
        guard let reason = Self.validWithdrawReason(reason) else { throw DelegationWithdrawError.invalidReason }
        for _ in 0 ..< 3 {
            do {
                return try withReportWriterLock { () throws -> DelegationWithdrawal in
                    try endSupersededLocked(
                        id: id, reason: reason, proof: proof, caller: caller, leadProject: leadProject, now: now,
                    )
                }
            } catch OrchestratorMessageError.busy {
                usleep(50000)
            }
        }
        throw DelegationWithdrawError.busy
    }

    private func endSupersededLocked(
        id: String, reason: String, proof: String, caller: String, leadProject: String?, now: Date,
    ) throws -> DelegationWithdrawal {
        guard var receipt = externalReceipt(id: id) else { throw DelegationWithdrawError.unknown(id) }
        guard Self.mayEndSuperseded(receipt, caller: caller, leadProject: leadProject) else {
            throw DelegationWithdrawError.foreign(id)
        }
        if receipt.withdrawnAt != nil {
            return DelegationWithdrawal(
                receipt: receipt, previousState: receipt.state, reason: receipt.reason ?? reason,
                alreadyWithdrawn: true,
            )
        }
        // Declined is already an end; a delegation a successor replaced is settled by that successor.
        guard receipt.state != .declined, !receipt.isSuperseded else {
            throw DelegationWithdrawError.tooLate(id, receipt.state)
        }
        // A report file still awaiting its booking would stay unbindable under the end: book it first.
        guard !pendingReports().contains(where: { $0.report.delegationID == id })
        else { throw DelegationWithdrawError.busy }
        let previous = receipt.state
        receipt.state = .declined
        receipt.reason = ExternalDelegationReceipt.redactedSummary(
            Self.supersededReasonPrefix + proof + ". " + reason,
        )
        receipt.supersededProof = ExternalDelegationReceipt.redactedSummary(proof)
        receipt.waitingFor = nil
        receipt.hostWait = nil
        receipt.attention = nil
        receipt.withdrawnAt = now
        receipt.updatedAt = now
        try save(receipt)
        finishApprovedStart(id)
        return DelegationWithdrawal(receipt: receipt, previousState: previous, reason: reason)
    }
}
