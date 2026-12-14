import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Finite child workflow. Effects and final authorization stay with the existing single consumers.
public struct BulkGoalResumeCoordinator: Sendable {
    public let reopenInbox: SessionReopenInbox
    public let resumeInbox: SessionReopenInbox

    public init(inbox: DelegationInbox) {
        reopenInbox = SessionReopenInbox(inbox: inbox)
        resumeInbox = SessionReopenInbox(inbox: inbox, resumesGoal: true)
    }

    /// Read outcomes before testing permission for NEW work; revocation must not hide past effects.
    public func observe(_ original: BulkGoalResumeItem) throws -> BulkGoalResumeItem {
        var item = original
        guard !item.outcome.isTerminal, let resume = item.resume else { return item }
        if let receipt = try existing(resume.id, in: resumeInbox) {
            item.observe(receipt)
        } else if let reopen = item.reopen, let receipt = try existing(reopen.id, in: reopenInbox) {
            item.reopenReceipt = receipt
            switch receipt.phase {
            case .queued, .opening: item.finish(.accepted, "ORIGINAL_REOPEN_PENDING: " + reopen.id)
            case .refused, .unknown:
                item.finish(
                    receipt.phase == .unknown ? .unknown : .refused,
                    receipt.detail ?? "ORIGINAL_REOPEN_" + receipt.phase.rawValue,
                )
            case .opened, .noOp: break
            }
        }
        return item
    }

    public func advance(_ original: BulkGoalResumeItem) throws -> BulkGoalResumeItem {
        var item = try observe(original)
        guard !item.outcome.isTerminal, !item.awaitsChildOutcome, let resume = item.resume else { return item }
        if try hasUncertainPredecessor(resume, in: resumeInbox, matchesGoal: true) {
            item.finish(.refused, "PRIOR_PENDING_OR_UNKNOWN: inspect original receipt; no new attempt.")
            return item
        }
        if let reopen = item.reopen {
            if try hasUncertainPredecessor(reopen, in: reopenInbox, matchesGoal: false) {
                item.finish(.refused, "PRIOR_REOPEN_PENDING_OR_UNKNOWN: inspect original receipt.")
                return item
            }
            item.reopenReceipt = try reopenInbox.submit(reopen)
            item = try observe(item)
            guard !item.outcome.isTerminal, !item.awaitsChildOutcome else { return item }
        }
        try item.observe(resumeInbox.submit(resume))
        return item
    }

    private func hasUncertainPredecessor(
        _ request: SessionReopenRequest, in store: SessionReopenInbox, matchesGoal: Bool,
    ) throws -> Bool {
        try store.receipts().contains {
            $0.request.id != request.id && $0.request.sessionID == request.sessionID
                && $0.request.accountID == request.accountID && $0.request.expectedThreadID == request.expectedThreadID
                && $0.request.expectedWorkingDirectory == request.expectedWorkingDirectory
                && (!matchesGoal || ($0.request.resumeGoalCreatedAt == request.resumeGoalCreatedAt
                        && $0.request.resumeGoalObjectiveSHA256 == request.resumeGoalObjectiveSHA256))
                && [.queued, .opening, .unknown].contains($0.phase)
        }
    }

    private func existing(_ id: String, in store: SessionReopenInbox) throws -> SessionReopenReceipt? {
        do { return try store.status(id: id) }
        catch SessionReopenInboxError.notFound { return nil }
    }
}
