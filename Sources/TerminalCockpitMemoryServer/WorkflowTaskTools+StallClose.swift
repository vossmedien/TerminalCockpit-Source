import CockpitInboxFeature
import Foundation
import SessionInsightFeature

extension DelegationMCPServer {
    func requireStallTargets(_ request: WorkflowOrphanControlRequest, sessions: [SessionInsightEntry]) throws {
        let listed = Set(stalledDelegations(in: sessions, project: request.projectID).compactMap { stall in
            inbox.externalReceipt(id: stall.delegationID)
                .flatMap { DelegationInbox.closesStall($0) ? stall.delegationID.lowercased() : nil }
        })
        guard request.taskIDs.allSatisfy(listed.contains) else { throw WorkflowTaskControlError.stale }
    }
}
