import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#355: an acceptance, journey or integration order (`execution_mode: acceptance`) binds tickets in
/// "Umgesetzt" and the tickets of accepted implementation orders; their column stays and they hold no WIP slot.
/// An implementation order keeps `BoardStartRule.lead`, where "Umgesetzt" stays closed.
extension CockpitBoardLeadStart {
    static func isAcceptance(_ request: DelegationRequest, earlier: [BoardLeadReservation]) -> Bool {
        (request.executionMode ?? request.contract?.executionMode) == .acceptance
            || earlier.contains { $0.acceptance != nil }
    }

    static func rule(_ rule: BoardStartRule, acceptance: Bool) -> BoardStartRule {
        acceptance ? .acceptance(continuing: rule.continuing) : rule
    }

    /// The acceptance rule, also releasing the item's binding once its lead accepted that delegation, which the
    /// reservation keeps for the board slot; any other rule or binding unchanged.
    static func releasingAccepted(
        _ rule: BoardStartRule, item: BoardItem, delegationID: String, bindings: CockpitBoardLeadBindings,
        inbox: DelegationInbox = .standard,
    ) async -> BoardStartRule {
        guard rule.isAcceptance, let bound = item.binding?.delegationID, bound != delegationID,
              bound != rule.continuing, !rule.releases.contains(bound),
              await accepted(bound, inbox: inbox) else { return rule }
        bindings.update { $0.noteRelease(bound, by: delegationID, reference: item.reference) }
        return rule.releasing(bound)
    }

    /// The lead's recorded decision on that delegation is `accepted`.
    nonisolated static func accepted(_ delegationID: String, inbox: DelegationInbox) async -> Bool {
        await Task.detached(priority: .utility) {
            inbox.externalReceipt(id: delegationID)?.cost?.leadDecision == "accepted"
        }.value
    }
}
