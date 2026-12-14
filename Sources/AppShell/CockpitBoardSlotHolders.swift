import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#282: which tickets in "In Arbeit" still have an active worker. Each board slot reads the receipt of every
/// bound, undelivered ticket in work and keeps the delegations without one (`BoardWIPLimits.holdsSlot`) in
/// `idle`; every WIP count passes it to `BoardWIPLimits.counts`. The column stays as the evidence puts it, only
/// the slot is free. Before the first pass `idle` is empty and every binding counts.
@MainActor
enum CockpitBoardSlotHolders {
    /// Lowercased delegation IDs bound to tickets in "In Arbeit" whose worker reported, stopped, ended, was
    /// refused, or has had no receipt for longer than one board slot.
    static var idle: Set<String> = []

    /// `BoardWIPLimits.counts` with this slot's `idle`: the count of every start check.
    static func counts(_ item: BoardItem) -> Bool {
        BoardWIPLimits.counts(item, idle: idle)
    }

    /// The facts housekeeping reads, keyed by delegation ID; the bound, undelivered tickets in work.
    nonisolated static func facts(
        of items: [BoardItem], inbox: DelegationInbox,
    ) async -> [String: BoardWorkerFact] {
        let ids = Set(items.compactMap { item in
            item.column == .inArbeit && !item.isDelivered ? item.binding?.delegationID : nil
        })
        return await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: ids.map { id in
                (id, CockpitBoardHousekeeping.fact(inbox.externalReceipt(id: id)))
            })
        }.value
    }

    /// The delegations of `items` whose binding takes no slot; the binding's age is the item's `updatedAt`.
    nonisolated static func idle(
        items: [BoardItem], facts: [String: BoardWorkerFact], now: Date,
    ) -> Set<String> {
        Set(items.compactMap { item -> String? in
            guard item.column == .inArbeit, let binding = item.binding, let fact = facts[binding.delegationID]
            else { return nil }
            let since = BoardReadyEscalation.readySince(item)
            return BoardWIPLimits.holdsSlot(fact, boundSince: since, now: now) ? nil : binding.delegationID.lowercased()
        })
    }

    /// A continuation of the delegation that held this very ticket takes its place and counts nothing new, also
    /// when a release (TC#41, lost worker) has hidden or removed the predecessor's binding meanwhile.
    nonisolated static func continuesSameTicket(
        _ reference: BoardIssueReference, continuing: String?, item: BoardItem, predecessorTicket: BoardIssueReference?,
    ) -> Bool {
        guard let continuing else { return false }
        if item.binding?.delegationID == continuing {
            return true
        }
        return predecessorTicket.map { BoardLeadReservations.same($0, reference) } ?? false
    }

    /// The ticket the continued delegation reserved or was bound to: the book first, else the board listing.
    static func predecessorTicket(
        of continuing: String?, book: BoardLeadReservations, items: [BoardItem],
    ) -> BoardIssueReference? {
        guard let continuing else { return nil }
        return book.ticket(of: continuing) ?? items.first { $0.binding?.delegationID == continuing }?.reference
    }

    /// The lead's newest decision on the worker's last report as housekeeping weighs it; nil without one. A desk
    /// decision made before that report decided an earlier round and frees nothing; a native one belongs to the
    /// handback of its own report, the newest of the delegation.
    static func verdict(on delegationID: String, inbox: DelegationInbox) async -> BoardLeadVerdict? {
        let (desk, reportedAt) = await Task.detached(priority: .utility) {
            let desk = CockpitBoardLeadDecisions.receipts(in: inbox)
                .filter { $0.phase == .done && $0.request.leadDecision?.delegationID == delegationID }
                .max { $0.request.createdAt < $1.request.createdAt }
            return (desk, inbox.externalReceipt(id: delegationID)?.report?.reportedAt)
        }.value
        if let desk, let decision = desk.request.leadDecision {
            guard decidesLastReport(decidedAt: desk.request.createdAt, reportedAt: reportedAt) else { return nil }
            return verdict(decision.outcome, deliveryNotApplicable: decision.deliveryNotApplicable)
        }
        let observation = try? await inbox.completionObservation()
        guard let native = observation.flatMap({ CockpitBoardDelegationFacts.handback(delegationID, in: $0) })?
            .decisions.last else { return nil }
        return verdict(native.outcome, deliveryNotApplicable: native.deliveryNotApplicable)
    }

    /// A decision counts for the last report only when it came after it; without a report time it counts.
    nonisolated static func decidesLastReport(decidedAt: Date, reportedAt: Date?) -> Bool {
        reportedAt.map { decidedAt >= $0 } ?? true
    }

    nonisolated static func verdict(
        _ outcome: LeadHandbackDecision.Outcome, deliveryNotApplicable: [String: String]?,
    ) -> BoardLeadVerdict? {
        switch outcome {
        case .changesRequested: .changesRequested
        case .accepted: deliveryNotApplicable?["commit"] != nil ? .acceptedWithoutCommit : .accepted
        case .externalDeliveryGate: nil
        }
    }
}
