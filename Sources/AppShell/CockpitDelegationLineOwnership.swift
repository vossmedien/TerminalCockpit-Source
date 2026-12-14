import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

struct DelegationLineOwnership {
    let lead: SessionID
    let projectID: ProjectID
    /// The project folder a lead delegates from; a worker asks from its own worktree.
    let leadPath: String
    /// The lead is the project's current binding; only then may it take over an earlier lead's line.
    let isBoundLead: Bool

    func owns(
        _ predecessor: String, linkedParent: SessionID?, handbacks: [LeadHandbackReceipt],
        receipt: ExternalDelegationReceipt?, isWorker: (SessionID) -> Bool,
    ) -> Bool {
        let handedBack = handbacks.filter { $0.delegationID == predecessor }
        let requester = receipt?.requesterSessionID.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:))
        if linkedParent == lead || requester == lead
            || handedBack.contains(where: { $0.lead.identity.sessionID == lead }) {
            return true
        }
        guard isBoundLead else { return false }
        guard handover(of: receipt) == nil else { return true }
        // A handback goes only to the project's lead, so its binding names an earlier lead of this project.
        if handedBack.contains(where: { ([$0.lead] + ($0.previousLeads ?? [])).contains(where: ofProject) }) {
            return true
        }
        guard let receipt, receipt.externalAgentID.isEmpty, receipt.workingDirectory == leadPath else { return false }
        // Only a tile on record as this project's lead: a user tile in the project folder is no lead (review
        // sample, P2-3). An older receipt naming neither requester nor parent keeps the folder rule.
        guard let asker = requester ?? linkedParent else { return true }
        return !isWorker(asker) && projectLeads(in: handbacks).contains(asker)
    }

    enum Handover: Equatable {
        case acceptanceHandedToLead(from: String)
        case boardStartInProject
    }

    /// How `receipt`'s delegation passed to this lead; nil when nobody handed it over. Only the project's
    /// bound lead takes it over: the report went to this project's lead, never to another project's.
    func handover(of receipt: ExternalDelegationReceipt?) -> Handover? {
        guard isBoundLead, let receipt else { return nil }
        if receipt.externalAgentID == DelegationInbox.boardStartAgentID, receipt.requesterSessionID == nil,
           receipt.workingDirectory == leadPath {
            return .boardStartInProject
        }
        guard receipt.leadAskedAt != nil, receipt.requesterAccepts != true,
              receipt.leadDecidesWithoutRequester,
              receipt.projectID.flatMap(UUID.init(uuidString:)) == projectID.rawValue
        else { return nil }
        return .acceptanceHandedToLead(from: receipt.externalAgentID)
    }

    /// The current lead and every lead a handback of this project was ever bound to.
    private func projectLeads(in handbacks: [LeadHandbackReceipt]) -> Set<SessionID> {
        let bindings = handbacks.flatMap { [$0.lead] + ($0.previousLeads ?? []) }.filter(ofProject)
        return Set(bindings.map(\.identity.sessionID) + [lead])
    }

    private func ofProject(_ binding: LeadHandbackBinding) -> Bool {
        binding.identity.projectID == projectID
    }
}

extension CockpitRootView {
    func delegationLineOwnership(_ lead: WorkspaceSession) -> DelegationLineOwnership {
        .init(
            lead: lead.id, projectID: lead.projectID, leadPath: lead.path,
            isBoundLead: orchestration?.projectLead(for: lead.projectID)?.sessionID == lead.id,
        )
    }
}
