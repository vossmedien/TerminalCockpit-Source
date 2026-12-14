import CockpitInboxFeature
import Foundation
import SessionInsightFeature

extension DelegationMCPServer {
    /// `close_stalled` names only delegations the project's `stalled_delegations` lists without a result
    /// (#75); the app checks the same again, and that the worker no longer runs, before it closes anything.
    func requireStallTargets(_ request: WorkflowOrphanControlRequest, sessions: [SessionInsightEntry]) throws {
        let listed = Set(stalledDelegations(in: sessions, project: request.projectID).compactMap { stall in
            inbox.externalReceipt(id: stall.delegationID)
                .flatMap { DelegationInbox.closesStall($0) ? stall.delegationID.lowercased() : nil }
        })
        guard request.taskIDs.allSatisfy(listed.contains) else { throw WorkflowTaskControlError.stale }
    }
}
