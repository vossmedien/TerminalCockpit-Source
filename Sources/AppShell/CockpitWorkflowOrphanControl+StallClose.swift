import CockpitInboxFeature
import CoreDomain
import Foundation

/// #75: a delegation that ended without a result, or whose worker rests stopped without one, stayed in
/// `stalled_delegations` with nothing to close it (2011: eight `started` receipts of stopped workers since
/// 17.11.). `cockpit_tasks close_stalled` closes each named one with the caller's reason.
extension CockpitRootView {
    /// Checks every named delegation before anything closes: each must qualify (`stale`) and the caller
    /// must be its lead or requester (`unauthorized`).
    func requireStallCloseTargets(_ request: WorkflowOrphanControlRequest) async throws {
        let inbox = DelegationInbox.standard
        let ids = request.taskIDs
        let receipts = await Task.detached(priority: .utility) {
            ids.compactMap { inbox.externalReceipt(id: $0) }
        }.value
        guard receipts.count == ids.count else { throw WorkflowTaskControlError.stale }
        for receipt in receipts {
            guard DelegationInbox.closesStall(receipt),
                  externalReportProject(receipt)?.rawValue.uuidString.lowercased() == request.projectID,
                  // A worker that still runs can still report; `cockpit_session_stop` ends it with its report.
                  !stalledWorkerMayRun(receipt)
            else { throw WorkflowTaskControlError.stale }
            guard mayCloseStall(receipt, caller: request.caller) else { throw WorkflowTaskControlError.unauthorized }
        }
    }

    /// Checked before `applying`, closed after it: a crash in between leaves `unknown`, never a replay.
    func applyStallClose(_ request: WorkflowOrphanControlRequest, inbox: WorkflowOrphanControlInbox) async throws {
        try await requireStallCloseTargets(request)
        _ = try inbox.transition(id: request.id, expected: .queued, to: .applying)
        let closed = await closeStalledDelegations(request)
        // The receipt's detail is capped at 8 KiB: the request keeps the IDs, the receipts their closure.
        _ = try inbox.transition(
            id: request.id, expected: .applying, to: closed.isEmpty ? .failed : .archived,
            detail: "\(closed.count) of \(request.taskIDs.count) delegations closed; "
                + "read cockpit_delegation_status.",
        )
        await publishSessionInsight()
    }

    /// The delegations closed; one that changed since the check stays as it is.
    func closeStalledDelegations(_ request: WorkflowOrphanControlRequest) async -> [String] {
        let inbox = DelegationInbox.standard
        let ids = request.taskIDs, reason = request.reason
        let closed = await Task.detached(priority: .utility) {
            ids.compactMap { inbox.closeStall(id: $0, reason: reason)?.id }
        }.value
        for id in closed {
            CockpitOrchestrationLog.logger.notice("delegation \(id, privacy: .public) closed without a result")
        }
        return closed
    }

    /// Only a proven absence closes it: the tile's process, the PTY host's and a backend that outlived its
    /// tile all count, as for the delegation state reconciliation (`writerProcessRunning`).
    private func stalledWorkerMayRun(_ receipt: ExternalDelegationReceipt) -> Bool {
        guard let worker = workerID(of: receipt) else { return false }
        let account = receipt.accountID.flatMap(UUID.init(uuidString:)).map(AccountID.init(rawValue:))
            ?? NativeInstructionJournal.shared.records["worker-handoff:" + receipt.id]?.receipt.target.accountID
        return writerProcessRunning(worker, account: account)
    }

    /// The project's lead or the tile that asked for it; an external operator passed the control gate.
    private func mayCloseStall(_ receipt: ExternalDelegationReceipt, caller: OrchestratorMessageCaller) -> Bool {
        guard caller.isManaged else { return true }
        if receipt.requesterSessionID?.lowercased() == caller.sessionID {
            return true
        }
        guard let project = externalReportProject(receipt),
              let lead = orchestration?.projectLead(for: project) else { return false }
        return lead.sessionID.rawValue.uuidString.lowercased() == caller.sessionID
            && lead.accountID.rawValue.uuidString.lowercased() == caller.accountID && lead.threadID == caller.threadID
    }
}
