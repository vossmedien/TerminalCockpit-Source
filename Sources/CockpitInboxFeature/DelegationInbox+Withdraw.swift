import Darwin
import Foundation

/// #348: why `cockpit_delegate_cancel` cannot withdraw a delegation; the text is the caller's refusal.
public enum DelegationWithdrawError: LocalizedError, Equatable {
    case unknown(String)
    case foreign(String)
    case invalidReason
    case tooLate(String, ExternalDelegationReceipt.State)
    case busy
    /// A write that would undo a withdrawal (`save` keeps `withdrawnAt` once set).
    case withdrawn(String)
    /// TC#400: a `superseded` end without a valid proof (commit not an ancestor of the target, no ticket link).
    case unproven(String)

    public var errorDescription: String? {
        switch self {
        case let .unknown(id): "Keine Delegation \(id) gefunden; nichts zurückgezogen."
        case let .foreign(id): "Delegation \(id) gehört einem anderen Auftraggeber; nur der Auftrag-Owner zieht zurück."
        case .invalidReason:
            "reason: Pflicht, nicht leer und höchstens \(DelegationInbox.maxWithdrawReasonLength) Zeichen."
        case let .tooLate(id, state):
            "Delegation \(id) ist \(state.rawValue) und nicht mehr zurückziehbar (nur received oder approved); "
                + "ein laufender Auftrag endet über Stopp (cockpit_session_stop) oder seinen Abbruchbericht. Liegt "
                + "sein Inhalt schon auf dem Standardbranch: superseded_commit oder superseded_ticket angeben."
        case .busy: "Der Beleg ist gerade gesperrt; mit derselben Anfrage gleich erneut versuchen."
        case let .withdrawn(id): "Delegation \(id) ist zurückgezogen; ihr Beleg ändert sich nicht mehr."
        case let .unproven(why): "superseded abgelehnt, nichts beendet: \(why)"
        }
    }
}

/// The receipt of a successful withdrawal: what the delegation was before and the owner's reason.
public struct DelegationWithdrawal: Equatable, Sendable {
    public let receipt: ExternalDelegationReceipt
    public let previousState: ExternalDelegationReceipt.State
    public let reason: String
    /// A repeated call: the delegation was withdrawn before; `reason` is the first one.
    public var alreadyWithdrawn = false
}

/// #348: the delegation's owner takes back an order that has not started. The receipt ends `declined` with the
/// owner's reason and `withdrawnAt`; no start path takes a `declined` receipt (`CockpitDelegationDeferrals.mayPlan`
/// and `mayLaunch` read `received` / `approved` only). The app frees file claims and the ticket binding when it
/// sees `withdrawnAt` (`CockpitDelegationWithdrawal`).
public extension DelegationInbox {
    static let maxWithdrawReasonLength = 500
    static let withdrawnReasonPrefix = "Vom Lead zurückgezogen: "

    /// Trimmed reason, or nil when it is empty or longer than `maxWithdrawReasonLength`.
    static func validWithdrawReason(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty || trimmed.count > maxWithdrawReasonLength ? nil : trimmed
    }

    /// Withdraws delegation `id` for the tile `requesterSessionID`. Read and written under the report writer lock,
    /// as `supersede` and `closeStall`: the state is checked where it is changed. A lock held by a report's
    /// commit is waited for briefly; off the main actor only.
    func withdraw(
        id: String, reason: String?, requesterSessionID: String, now: Date = Date(),
    ) throws -> DelegationWithdrawal {
        guard let reason = Self.validWithdrawReason(reason) else { throw DelegationWithdrawError.invalidReason }
        for _ in 0 ..< 3 {
            do {
                return try withdrawLocked(id: id, reason: reason, requester: requesterSessionID, now: now)
            } catch OrchestratorMessageError.busy {
                usleep(50000)
            }
        }
        throw DelegationWithdrawError.busy
    }

    private func withdrawLocked(
        id: String, reason: String, requester: String, now: Date,
    ) throws -> DelegationWithdrawal {
        try withReportWriterLock { () throws -> DelegationWithdrawal in
            guard var receipt = externalReceipt(id: id) else { throw DelegationWithdrawError.unknown(id) }
            guard receipt.requesterSessionID?.lowercased() == requester.lowercased() else {
                throw DelegationWithdrawError.foreign(id)
            }
            // Asked again (a lost answer): the same receipt with its first reason, no second change.
            if receipt.withdrawnAt != nil {
                let first = receipt.reason.map { $0.replacingOccurrences(of: Self.withdrawnReasonPrefix, with: "") }
                return DelegationWithdrawal(
                    receipt: receipt, previousState: receipt.state, reason: first ?? reason, alreadyWithdrawn: true,
                )
            }
            guard [.received, .approved].contains(receipt.state), receipt.report == nil, !receipt.isSuperseded else {
                throw DelegationWithdrawError.tooLate(id, receipt.state)
            }
            let previous = receipt.state
            receipt.state = .declined
            receipt.reason = ExternalDelegationReceipt.redactedSummary(Self.withdrawnReasonPrefix + reason)
            receipt.waitingFor = nil
            receipt.hostWait = nil
            receipt.withdrawnAt = now
            receipt.updatedAt = now
            try save(receipt)
            // An approved start's content is of no use any more; the receipt no longer says `approved`.
            finishApprovedStart(id)
            return DelegationWithdrawal(receipt: receipt, previousState: previous, reason: reason)
        }
    }
}

extension DelegationInbox {
    /// A receipt as `save` writes it: a withdrawal is final, so a copy read before it (an app write racing the
    /// helper's `withdraw`) never drops `withdrawnAt` and its end state (#348).
    func withdrawalKept(_ receipt: ExternalDelegationReceipt) throws -> ExternalDelegationReceipt {
        guard receipt.withdrawnAt == nil, externalReceipt(id: receipt.id)?.withdrawnAt != nil else { return receipt }
        throw DelegationWithdrawError.withdrawn(receipt.id)
    }

    /// `body` under the report writer lock, as `withdraw`; false when the lock stayed busy (#363).
    func underWithdrawLock(_ body: () -> Bool) -> Bool {
        withdrawLockAttempt(body) ?? false
    }

    /// `body` under the report writer lock, or nil after three busy tries. #363: `body` never runs without
    /// the lock: an unlocked write could undo a withdrawal or a report committed meanwhile.
    func withdrawLockAttempt(_ body: () -> Bool) -> Bool? {
        for attempt in 0 ..< 3 {
            if let value = try? withReportWriterLock(body) {
                return value
            }
            if attempt < 2 {
                usleep(50000)
            }
        }
        return nil
    }
}

/// #363: the acceptance path of #348 (`continues` an unstarted delegation) decided on receipts read before the
/// lock, and `supersede` then replaced a predecessor that had started meanwhile. Here the decision is read where
/// it is written: a predecessor still `received` or `approved`, without a report, and `admits` (the lead's rules,
/// `CockpitDelegationSupersede.replaces`) over both receipts as they are under the lock. A predecessor that
/// started stays for the placement, which stops its tile. The end is `supersede`'s: one abort report and
/// `supersededBy`; its approved start content goes, as at a withdrawal, so nothing starts it again.
public extension DelegationInbox {
    func supersedeUnstarted(
        id: String, by successor: String, reason: String, now: Date = Date(),
        admits: (_ predecessor: ExternalDelegationReceipt, _ successor: ExternalDelegationReceipt?) -> Bool,
    ) -> ExternalDelegationReceipt? {
        guard id != successor, ExternalDelegationReceipt.isValidID(id), ExternalDelegationReceipt.isValidID(successor)
        else { return nil }
        for attempt in 0 ..< 3 {
            do {
                return try supersedeUnstartedLocked(id: id, by: successor, reason: reason, now: now, admits: admits)
            } catch OrchestratorMessageError.busy {
                if attempt < 2 {
                    usleep(50000)
                }
            } catch {
                return nil
            }
        }
        return nil
    }

    private func supersedeUnstartedLocked(
        id: String, by successor: String, reason: String, now: Date,
        admits: (ExternalDelegationReceipt, ExternalDelegationReceipt?) -> Bool,
    ) throws -> ExternalDelegationReceipt? {
        try withReportWriterLock { () throws -> ExternalDelegationReceipt? in
            guard var receipt = externalReceipt(id: id) else { return nil }
            // Asked again: the receipt this successor already replaced.
            guard receipt.supersededBy == nil else { return receipt.supersededBy == successor ? receipt : nil }
            let next = externalReceipt(id: successor)
            let nextOpen = next.map {
                $0.withdrawnAt == nil && !$0.isSuperseded && ![.declined, .ended, .failedStart].contains($0.state)
            } ?? true
            guard nextOpen, receipt.withdrawnAt == nil, [.received, .approved].contains(receipt.state),
                  receipt.report == nil, !pendingReports().contains(where: { $0.report.delegationID == id }),
                  admits(receipt, next)
            else { return nil }
            let report = Self.supersedeReport(id: id, by: successor, reason: reason)
            try submit(report)
            if receipt.externalAgentID.isEmpty {
                receipt.record(report, now: now)
            } else {
                // An agent's acceptor records the report file on its normal path (TC#64), as in `supersede`.
                receipt.state = .ended
                receipt.reason = ExternalDelegationReceipt.redactedSummary(report.summary)
                receipt.attention = nil
            }
            receipt.waitingFor = nil
            receipt.supersededBy = successor
            receipt.updatedAt = now
            try save(receipt)
            finishApprovedStart(id)
            return receipt
        }
    }
}
