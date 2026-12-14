import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// Every approval path uses the same original lead fence and persisted admission outcome.
    func startApprovedDelegation(
        _ pending: PendingDelegation, execution: CockpitCompanionExecution? = nil,
        stillCurrent: @escaping @MainActor () -> Bool = { true },
    ) async throws -> SessionID? {
        guard stillCurrent(), delegationStillNeedsPlanning(pending.id) else { return nil }
        try execution?.require()
        let authority = try projectLeadDelegationOperation(pending)
        let inbox = DelegationInbox.standard
        let id = pending.id
        CockpitApprovedStarts.inFlight.insert(id)
        defer { CockpitApprovedStarts.inFlight.remove(id) }
        let start = CockpitApprovedStart(
            action: pending.action, pending: pending,
            explicitAccount: ClaudeAPISessionSupport.explicitAccount(delegation: id), requiresDevice: execution != nil,
        )
        // The content is on disk before the receipt says approved: this task ends with the app.
        let approved = try await Task.detached(priority: .utility) {
            if inbox.sessionReceipt(id: id) == nil {
                return inbox.isExternalReceiptMissing(id: id)
            }
            try inbox.retainApprovedStart(start, id: id)
            return inbox.settleSessionReceipt(id: id, state: .approved)
        }.value
        do {
            guard stillCurrent() else { throw CancellationError() }
            try execution?.require()
            guard let worker = try await CockpitDelegationDeferrals.startAfterApproval(approved, start: {
                try await startWorker(
                    pending.action, origin: pending.requester, delegationID: pending.id,
                    execution: execution, autonomous: authority,
                )
            }) else { return nil }
            settleDelegationReceipt(pending.id, state: .started, worker: worker)
            return worker
        } catch {
            // The device's question opens again: an unstarted start goes back to being a question.
            if execution != nil, await Self.externalStartEnd(id, journal: .shared) == .declined {
                await Task.detached(priority: .utility) { inbox.reopenApprovedStart(id) }.value
            }
            throw error
        }
    }

    /// The same start after a restart: its receipt already says approved. The lead fence is built anew
    /// and checked like the first time; a stored plan is taken up, never started beside itself.
    func resumeApprovedSessionDelegation(_ pending: PendingDelegation, in inbox: DelegationInbox) async {
        do {
            let authority = try projectLeadDelegationOperation(pending)
            let worker = try await startWorker(
                pending.action, origin: pending.requester, delegationID: pending.id, autonomous: authority,
            )
            settleDelegationReceipt(pending.id, state: .started, worker: worker)
        } catch {
            guard CockpitDelegationDeferrals.mayLaunch(inbox.sessionReceipt(id: pending.id)) else { return }
            // Capacity comes back: the next pass tries again until the start's attempts run out.
            guard !CockpitDelegationDeferrals.isRetryable(error) else { return }
            if await Self.externalStartEnd(pending.id, journal: .shared) == .declined {
                declineDelegation(pending.id, requester: pending.requester, reason: error.localizedDescription)
            } else if let receipt = inbox.sessionReceipt(id: pending.id) {
                await endApprovedStart(receipt, state: .unknown, reason: error.localizedDescription, in: inbox)
            }
        }
    }
}
