import CodexAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    static let quotaParkDetail = "Der gebundene Projekt-Lead hat sein Accountkontingent erreicht; diesen Abschnitt "
        + "nach Freigabe im selben Thread fortsetzen."
    static let blockedParkDetail = "Das native Goal des gebundenen Projekt-Leads ist blockiert; diesen Abschnitt "
        + "nach Klärung der Abhängigkeit im selben Thread fortsetzen."

    /// A native limit parks only this delivery so the next project may proceed.
    /// The original Lead, native Goal, instruction receipts and result identity stay intact.
    func parkUnavailableProjectLead(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) async -> Bool {
        let resultID = delivery.currentResultInstructionID.uuidString
        guard let record = await campaignTextRecord(resultID, projectID: delivery.projectID),
              record.receipt.projectLead == binding, record.receipt.target.projectID == delivery.projectID,
              record.receipt.target.sessionID == binding.sessionID,
              record.receipt.target.accountID == binding.accountID,
              [.waiting, .sending, .accepted, .resultSubmitted, .verified].contains(record.receipt.phase)
        else { return false }
        guard let sessionCommands, validProjectLeadChat(binding),
              let goal = try? await sessionCommands.readThreadGoal(
                  accountID: binding.accountID, threadID: binding.threadID,
              ), let detail = Self.parkDetail(for: delivery, goalState: goal.state) else { return false }
        guard let current = orchestration?.state.projectLeadCampaigns?.first(where: {
            $0.originalRequestID == campaign.originalRequestID
        }) else { return false }
        guard current.status == .active, current.currentDelivery == delivery,
              validProjectLeadChat(binding) else { return false }
        await park(
            current, delivery: delivery,
            detail: detail,
        )
        return true
    }

    static func isRecoverablyParked(_ delivery: ProjectLeadCampaign.Delivery) -> Bool {
        delivery.status == .parked && delivery.result == nil
            && (delivery.detail == quotaParkDetail || delivery.detail == blockedParkDetail)
    }

    static func mayConsumeCampaignResult(_ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery)
        -> Bool {
        campaign.status == .active || (campaign.status == .parked && isRecoverablyParked(delivery))
    }

    static func shouldParkCampaignDelivery(
        _ delivery: ProjectLeadCampaign.Delivery, goalState: CodexThreadGoalState,
    ) -> Bool {
        parkDetail(for: delivery, goalState: goalState) != nil
    }

    private static func parkDetail(
        for delivery: ProjectLeadCampaign.Delivery, goalState: CodexThreadGoalState,
    ) -> String? {
        guard delivery.status == .dispatched, delivery.result == nil else { return nil }
        switch goalState {
        case .usageLimited: return quotaParkDetail
        case .blocked: return blockedParkDetail
        default: return nil
        }
    }

    func park(_ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, detail: String) async {
        guard let controller = orchestration,
              let current = controller.state.projectLeadCampaigns?.first(where: { $0.id == campaign.id }),
              let index = current.deliveries.firstIndex(where: { $0.deliveryID == delivery.deliveryID }),
              current.deliveries[index] == delivery,
              current.deliveries[index].status != .completed, current.deliveries[index].result == nil else { return }
        var updated = current
        updated.deliveries[index].status = .parked
        updated.deliveries[index].detail = detail
        // An unresolved project keeps its own evidence, but does not stall every other project.
        updated.status = updated.currentDelivery == nil ? .parked : .active
        try? await controller.updateProjectLeadCampaign(updated)
    }
}
