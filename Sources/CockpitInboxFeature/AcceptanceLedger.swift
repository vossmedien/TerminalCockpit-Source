import CoreDomain
import Foundation
import PersistenceAPI

/// The acceptance budget of one delegation, measured next to its cost (SPAR-AC-7). A third
/// correction round is refused before it is recorded; the lead keeps its three ways out.
public extension ExternalDelegationReceipt {
    var acceptanceBudget: AcceptanceBudget {
        .init(
            correctionRounds: cost?.correctionRounds ?? 0, reviewCostUSD: cost?.reviewCostUSD,
            reviewTokens: cost?.reviewTokens,
        )
    }
}

public extension DelegationInbox {
    /// The order's acceptance as the receipts measured it: accepted of decided, open parts, rounds
    /// and the review cost. A part whose review was not measured keeps the cost unknown.
    func acceptanceLedger(projectID: String? = nil, limit: Int = 200) -> AcceptanceLedger {
        let receipts = recentReceipts(limit: limit).filter { receipt in
            guard let projectID else { return true }
            return receipt.projectID?.caseInsensitiveCompare(projectID) == .orderedSame
        }
        let decided = receipts.filter { ["accepted", "changesRequested"].contains($0.cost?.leadDecision ?? "") }
        let accepted = decided.count { $0.cost?.leadDecision == "accepted" }
        let open = receipts.count {
            $0.report == nil && ![ExternalDelegationReceipt.State.declined, .ended, .failedStart].contains($0.state)
        }
        return .aggregate(
            decided.map(\.acceptanceBudget), accepted: accepted, decided: decided.count, open: open,
        )
    }

    /// Notes the lead's measured review cost of one delegation; nil stays "not measured".
    @discardableResult
    func noteSessionReviewCost(id: String, costUSD: Double?, tokens: Int?, now: Date = Date()) -> Bool {
        guard costUSD != nil || tokens != nil else { return false }
        return updateSessionCost(id: id, now: now) {
            $0.reviewCostUSD = costUSD
            $0.reviewTokens = tokens
        }
    }
}

public enum AcceptanceGate {
    /// Whether another correction round fits the budget; the three ways out are named by the refusal.
    public static func refusal(correctionRounds: Int) -> AcceptanceRefusal? {
        AcceptanceBudget(correctionRounds: correctionRounds).refusal()
    }
}
