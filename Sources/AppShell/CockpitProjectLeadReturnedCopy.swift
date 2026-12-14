import CoreDomain
import Foundation
import OrchestrationFeature

/// What a pass did with a copy a crash left between `store.add` and the old intent's close (1790).
enum CockpitReturnedLeadCopy: Equatable {
    case none
    /// Not delivered yet and the old intent can reach its returned lead: the copy falls away.
    case dropped
    /// Not delivered yet, but the old intent cannot be delivered (an iPhone message's device lease
    /// does not survive a restart, or the lead's tile is gone): the copy carries it, the old one closes.
    case copyWins
    /// The journal holds a live copy already: the old intent closes as forwarded (to the copy's lead,
    /// when that is another one).
    case delivered(ProjectLeadBinding?)
}

extension CockpitRootView {
    /// Runs before any hand-over or pending delivery of the same pass, so a copy dropped here is never sent.
    func settleReturnedProjectLeadCopies() {
        let journal = NativeInstructionJournal.shared
        let store = CockpitProjectLeadPendingMessages.shared
        for record in journal.waitingRecords() {
            let receipt = record.receipt
            let route = projectLeadInputRoute(receipt)
            let settled = Self.settleReturnedLeadCopy(
                receipt, route: route, status: receipt.projectLead.flatMap(projectLeadStatus),
                oldDeliverable: returnedLeadInputDeliverable(receipt, route: route), store: store, journal: journal,
            )
            let intent = receipt.intentID
            guard settled != .none, settled != .dropped,
                  CockpitProjectLeadInputFollowMemory.following.insert(intent).inserted else { continue }
            Task {
                defer { CockpitProjectLeadInputFollowMemory.following.remove(intent) }
                do {
                    try await closeReturnedLeadInput(record, settled: settled, store: store)
                } catch {
                    CockpitOrchestrationLog.logger.error("lead input \(intent, privacy: .public) stays waiting")
                }
            }
        }
    }

    private func closeReturnedLeadInput(
        _ record: NativeInstructionRecord, settled: CockpitReturnedLeadCopy, store: CockpitProjectLeadPendingMessages,
    ) async throws {
        let receipt = record.receipt
        let journal = NativeInstructionJournal.shared
        var destination: ProjectLeadBinding?
        if case let .delivered(named) = settled {
            destination = named
            try await Self.closeReturnedLeadInput(
                receipt, destination: named, detail: leadInputForwarded(named), journal: journal,
            )
        } else {
            let next = Self.followedProjectLeadIntent(receipt.intentID)
            guard let message = store.messages.first(where: { $0.id == next }) else { return }
            // The copy stays claimed until the old intent closed; it was there before this pass, so a
            // lost compare-and-set keeps it (`journalHolds`: nothing to add, nothing to take back).
            try await Self.handOverProjectLeadInput(message, journalHolds: true, store: store) {
                try await Self.closeReturnedLeadInput(
                    receipt, destination: nil, detail: Self.leadInputForwardedNeutral, journal: journal,
                )
            }
        }
        finishProjectLeadHandOver(receipt, destination: destination)
    }

    /// Only the Mac's own message keeps its authority across a restart; at the same lead on its other
    /// account the existing rebind delivers it, at the returned lead its tile must still be there.
    func returnedLeadInputDeliverable(
        _ receipt: NativeInstructionReceipt,
        route: CockpitProjectLeadInputRoute,
    ) -> Bool {
        guard receipt.authorizationScope == ProjectLeadBinding.userInstructionScope else { return false }
        if case .sameLead = route {
            return true
        }
        return validProjectLeadInstruction(receipt)
    }

    /// While a live copy exists the old intent waits: the next pass decides which one goes, so the
    /// old tile's queue can never send it beside its copy.
    func waitsForProjectLeadCopy(_ receipt: NativeInstructionReceipt) -> Bool {
        guard Self.returnedBindingSettles(
            receipt, route: projectLeadInputRoute(receipt), status: receipt.projectLead.flatMap(projectLeadStatus),
        ) else { return false }
        let next = Self.followedProjectLeadIntent(receipt.intentID)
        return CockpitProjectLeadPendingMessages.shared.messages.contains { $0.id == next }
            || NativeInstructionJournal.shared.records[next.uuidString].map {
                Self.liveCopy($0.receipt, journal: .shared, store: .shared)
            } == true
    }

    private func projectLeadStatus(_ binding: ProjectLeadBinding) -> ProjectLeadAssignmentStatus? {
        orchestration?.projectLeadAssignmentStatus(for: binding.projectID)
    }

    /// A copy that failed, or was refused without going on, carries nothing any more; one handed on
    /// (named or neutral) lives on in its own continuation.
    static func liveCopy(
        _ copy: NativeInstructionReceipt, journal: NativeInstructionJournal,
        store: CockpitProjectLeadPendingMessages, hops: Int = 4,
    ) -> Bool {
        switch copy.phase {
        case .failed: return false
        case .rejected:
            guard copy.forwardedTo != nil || copy.detail == leadInputForwardedNeutral, hops > 0 else { return false }
            // Handed on: it lives exactly as long as its own continuation does.
            let next = followedProjectLeadIntent(copy.intentID)
            if store.messages.contains(where: { $0.id == next }) {
                return true
            }
            return journal.records[next.uuidString]
                .map { liveCopy($0.receipt, journal: journal, store: store, hops: hops - 1) } ?? false
        default: return true
        }
    }

    /// Exactly the old binding is back, or the same lead on its other account. Without a bound lead
    /// the old intent is refused as before and its copy carries the message.
    static func returnedBindingSettles(
        _ receipt: NativeInstructionReceipt, route: CockpitProjectLeadInputRoute,
        status: ProjectLeadAssignmentStatus?,
    ) -> Bool {
        guard receipt.phase == .waiting, followsAnyLead(receipt), let old = receipt.projectLead else { return false }
        switch route {
        case .sameLead: return true
        case .stays: return status == .bound(old)
        case .currentLead, .awaitsRebind: return false
        }
    }

    /// Either the old intent or its copy goes, never both and never neither. A copy in flight is
    /// decided by that delivery's next pass; the old intent waits meanwhile (`waitsForProjectLeadCopy`).
    static func settleReturnedLeadCopy(
        _ receipt: NativeInstructionReceipt, route: CockpitProjectLeadInputRoute,
        status: ProjectLeadAssignmentStatus?, oldDeliverable: Bool,
        store: CockpitProjectLeadPendingMessages, journal: NativeInstructionJournal,
    ) -> CockpitReturnedLeadCopy {
        guard returnedBindingSettles(receipt, route: route, status: status),
              let old = receipt.projectLead else { return .none }
        let next = followedProjectLeadIntent(receipt.intentID)
        if let copy = journal.records[next.uuidString]?.receipt {
            guard liveCopy(copy, journal: journal, store: store) else { return .none }
            // A closed intent names only another lead (`forwardsToCurrentLead`); at the returned lead
            // itself it closes with the neutral fact.
            return .delivered(copy.projectLead.flatMap { $0.id != old.id && $0.sessionID != old.sessionID ? $0 : nil })
        }
        guard store.messages.contains(where: { $0.id == next }) else { return .none }
        guard oldDeliverable else { return .copyWins }
        guard store.claim(next) else { return .none }
        defer { store.release(next) }
        store.remove(next)
        return .dropped
    }

    /// Compare-and-set on the waiting receipt: a send of the old intent that began meanwhile wins.
    static func closeReturnedLeadInput(
        _ receipt: NativeInstructionReceipt, destination: ProjectLeadBinding?, detail: String,
        journal: NativeInstructionJournal,
    ) async throws {
        _ = try await journal.transition(
            receipt.intentID, to: .rejected, detail: detail, forwardedTo: destination, expectedReceipt: receipt,
        )
    }
}
