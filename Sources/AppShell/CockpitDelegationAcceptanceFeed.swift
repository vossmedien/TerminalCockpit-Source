import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature
import ProjectFeature

/// D5's lead decisions as the model register's learning input: a report the lead accepted counts
/// for its model and class, one it sent back for changes counts against them. Receipts without a
/// class, a model or a decision say nothing.
struct CockpitDelegationAcceptanceFeed: DelegationAcceptanceFeed {
    func outcomes() async -> [DelegationAcceptanceOutcome] {
        await Task.detached(priority: .utility) {
            Self.outcomes(DelegationInbox.standard.recentReceipts(limit: 2000))
        }.value
    }

    static func outcomes(_ receipts: [ExternalDelegationReceipt]) -> [DelegationAcceptanceOutcome] {
        receipts.compactMap { receipt in
            guard let provider = receipt.provider, let model = receipt.cost?.model ?? receipt.model,
                  let raw = receipt.jevRecommendation?.taskClass, let taskClass = DelegationTaskClass(rawValue: raw)
            else { return nil }
            let accepted: Bool
            switch receipt.cost?.leadDecision {
            case "accepted": accepted = true
            case "changesRequested": accepted = false
            default: return nil
            }
            return .init(
                delegationID: receipt.id, modelKey: provider + "/" + model, taskClass: taskClass, accepted: accepted,
            )
        }
    }
}
