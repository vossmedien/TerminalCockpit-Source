import CockpitInboxFeature
import CoreDomain
import Foundation

/// Where a campaign text is now. Since #17 option 1 (user decision 27.11.2026) a campaign brief or
/// result instruction still waiting at a lead the Cockpit replaced goes to the new lead exactly once,
/// like a user's message (`followProjectLeadInput`). The campaign follows that copy instead of parking.
enum CampaignTextHolding {
    /// Never journaled: the text has not been sent yet.
    case unsent
    /// The journal could not be read; nothing is decided in this pass.
    case unreadable
    /// Handed over; the copy waits in the pending store for the project's current lead.
    case onItsWay
    /// Handed over, but the copy is neither journaled nor waiting any more.
    case lost
    /// The record that holds the text: the original, or the copy at the lead it followed.
    case at(NativeInstructionRecord)
}

extension CockpitRootView {
    static let campaignTextLostDetail = "Der Abschnitt ging beim Lead-Wechsel an den neuen Projekt-Lead, "
        + "seine Kopie ist aber nicht mehr auffindbar; kein Folgestart. Bei Bedarf neu beauftragen."
    static let campaignTextFollowedDetail = "Projekt-Lead gewechselt; der Abschnitt ging an den neuen Lead."

    /// A closed receipt that went on to the current lead, named or neutral (`liveCopy` uses the same
    /// test). Any other rejection is a refusal and parks the section.
    static func campaignTextWasHandedOver(_ receipt: NativeInstructionReceipt) -> Bool {
        receipt.phase == .rejected && (receipt.forwardedTo != nil || receipt.detail == leadInputForwardedNeutral)
    }

    /// Follows a campaign text through its hand-overs to the record that holds it now.
    func campaignTextHolding(_ intentID: String, projectID: ProjectID) async -> CampaignTextHolding {
        let journal = NativeInstructionJournal.shared
        let first: NativeInstructionRecord?
        do {
            first = try await journal.lookup(intentID)
        } catch {
            return .unreadable
        }
        guard var record = first else { return .unsent }
        for _ in 0 ..< 8 {
            guard Self.campaignTextWasHandedOver(record.receipt) else { return .at(record) }
            switch await followedCampaignText(record.receipt, projectID: projectID) {
            case let .at(copy): record = copy
            case let other: return other
            }
        }
        return .at(record)
    }

    /// The copy of one hand-over: journaled under the derived intent, or, when it started the project's
    /// lead, under that lead's start request (`startProjectLead`); otherwise still pending or lost.
    private func followedCampaignText(
        _ receipt: NativeInstructionReceipt, projectID: ProjectID,
    ) async -> CampaignTextHolding {
        let journal = NativeInstructionJournal.shared
        let next = Self.followedProjectLeadIntent(receipt.intentID)
        do {
            if let copy = try await journal.lookup(next.uuidString) {
                return .at(copy)
            }
            if CockpitProjectLeadPendingMessages.shared.messages.contains(where: { $0.id == next }) {
                return .onItsWay
            }
            // The delivery journals the copy before it leaves the pending store.
            if let copy = try await journal.lookup(next.uuidString) {
                return .at(copy)
            }
            if let lead = orchestration?.projectLead(for: projectID),
               let start = try await journal.lookup(lead.id.uuidString), Self.startRequest(start.text, carries: next) {
                return .at(start)
            }
            return .lost
        } catch {
            return .unreadable
        }
    }

    /// The brief followed to a new lead: the section continues there under the copy's intent, and the
    /// binding is taken from the copy once the new lead accepted it.
    static func adoptingFollowedBrief(
        _ delivery: ProjectLeadCampaign.Delivery, copyIntentID: String,
    ) -> ProjectLeadCampaign.Delivery {
        var adopted = delivery
        adopted.instructionIntentID = copyIntentID
        adopted.binding = nil
        adopted.detail = campaignTextFollowedDetail
        return adopted
    }

    /// The result instruction followed to a new lead: the section is bound to that lead from now on.
    /// A copy that started the lead is its start request, without a lead binding the native reply could
    /// be read under; the section then asks again with a renewed identity, and an answer to the old
    /// one is acknowledged as stale.
    static func adoptingFollowedResult(
        _ delivery: ProjectLeadCampaign.Delivery, lead: ProjectLeadBinding, startedLead: Bool,
    ) -> ProjectLeadCampaign.Delivery {
        var adopted = delivery
        adopted.binding = lead
        adopted.detail = campaignTextFollowedDetail
        if startedLead {
            adopted.renewResultInstructionID()
        }
        return adopted
    }

    /// The campaign text is at `lead`. A start request carries no lead binding; its target names the
    /// lead's project and session, the account may since have changed like `isSameLead` allows.
    static func campaignText(_ receipt: NativeInstructionReceipt, isAt lead: ProjectLeadBinding) -> Bool {
        if let bound = receipt.projectLead {
            return lead.isSameLead(as: bound)
        }
        return receipt.target.projectID == lead.projectID && receipt.target.sessionID == lead.sessionID
    }

    /// One result instruction that followed a lead change: where it was first sent and the record that
    /// holds it now.
    struct CampaignResultHop {
        let sentTo: SessionID
        let holder: NativeInstructionReceipt
    }

    /// The section reached `lead`: its brief is there, or a result instruction, first sent to a lead the
    /// section had reached, followed there (#17 option 1). A chain of lead changes is followed hop by hop.
    static func campaignSectionReached(
        _ lead: ProjectLeadBinding, brief: NativeInstructionReceipt, hops: [CampaignResultHop],
    ) -> Bool {
        var reached: Set<SessionID> = [brief.target.sessionID]
        var holders: [NativeInstructionReceipt] = []
        var changed = true
        while changed {
            changed = false
            for hop in hops where reached.contains(hop.sentTo) && !reached.contains(hop.holder.target.sessionID) {
                reached.insert(hop.holder.target.sessionID)
                holders.append(hop.holder)
                changed = true
            }
        }
        if brief.target.sessionID == lead.sessionID {
            return true
        }
        return holders.contains { $0.target.sessionID == lead.sessionID && campaignText($0, isAt: lead) }
    }

    /// `campaignSectionReached` with the journal's facts for every result instruction of the delivery.
    func campaignSectionReached(
        _ lead: ProjectLeadBinding, brief: NativeInstructionReceipt, delivery: ProjectLeadCampaign.Delivery,
    ) async -> Bool {
        if brief.target.sessionID == lead.sessionID {
            return true
        }
        return await Self.campaignSectionReached(lead, brief: brief, hops: campaignResultHops(delivery))
    }

    /// Every result instruction of the delivery that followed a lead change.
    func campaignResultHops(_ delivery: ProjectLeadCampaign.Delivery) async -> [CampaignResultHop] {
        let resultIDs = [delivery.currentResultInstructionID] + delivery.supersededResultInstructionIDs.sorted {
            $0.uuidString < $1.uuidString
        }
        var hops: [CampaignResultHop] = []
        for resultID in resultIDs.map(\.uuidString) {
            guard let original = try? await NativeInstructionJournal.shared.lookup(resultID),
                  case let .at(holder) = await campaignTextHolding(resultID, projectID: delivery.projectID),
                  holder.receipt.intentID != resultID else { continue }
            hops.append(.init(sentTo: original.receipt.target.sessionID, holder: holder.receipt))
        }
        return hops
    }

    /// The sessions whose workers belong to the section: the bound lead and, once the result instruction
    /// followed a lead change, the lead that took the brief and started the work. A start request names
    /// that lead only through its target, so the session is read there.
    func campaignWorkSessions(
        _ delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) async -> Set<SessionID> {
        guard let intent = delivery.instructionIntentID,
              let brief = try? await NativeInstructionJournal.shared.lookup(intent) else { return [binding.sessionID] }
        return [binding.sessionID, brief.receipt.target.sessionID]
    }

    /// A result from a lead the section's result instruction is moving to arrives before the next pass
    /// rebinds the section: it waits for that pass instead of parking the section.
    func campaignResultAwaitsFollow(
        _ result: ProjectLeadCampaignResult, delivery: ProjectLeadCampaign.Delivery,
    ) async -> Bool {
        guard result.sourceSessionID != delivery.binding?.sessionID else { return false }
        let resultID = delivery.currentResultInstructionID.uuidString
        switch await campaignTextHolding(resultID, projectID: delivery.projectID) {
        case .onItsWay:
            return true
        case let .at(holder):
            return holder.receipt.intentID != resultID && holder.receipt.target.sessionID == result.sourceSessionID
        case .unsent, .unreadable, .lost:
            return false
        }
    }

    /// The brief's record for this pass; nil when the pass ends here: its copy is on its way, the section
    /// was parked, or a followed brief was adopted and continues under the copy's intent.
    func campaignBriefRecord(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, intentID: String,
    ) async -> NativeInstructionRecord? {
        switch await campaignTextHolding(intentID, projectID: delivery.projectID) {
        case .unsent, .unreadable:
            await park(campaign, delivery: delivery, detail: "Nativer Zustellbeleg ist nicht lesbar; kein Ersatzstart.")
        case .onItsWay:
            break
        case .lost:
            await park(campaign, delivery: delivery, detail: Self.campaignTextLostDetail)
        case let .at(record) where record.receipt.intentID != intentID:
            // The brief followed a lead change (#17 option 1): the section continues at the new lead.
            let adopted = Self.adoptingFollowedBrief(delivery, copyIntentID: record.receipt.intentID)
            await storeAdoptedCampaignDelivery(campaign, from: delivery, to: adopted)
        case let .at(record):
            return record
        }
        return nil
    }

    /// The section is bound to `binding`: the brief is there on that account, or, at another session,
    /// a followed result instruction carried the section there.
    func campaignSectionIsBound(
        to binding: ProjectLeadBinding, brief: NativeInstructionReceipt, delivery: ProjectLeadCampaign.Delivery,
    ) async -> Bool {
        if binding.sessionID == brief.target.sessionID {
            return binding.accountID == brief.target.accountID
        }
        return await campaignSectionReached(binding, brief: brief, delivery: delivery)
    }

    /// A result instruction that followed a lead change binds the section to the lead that has it now;
    /// one whose copy vanished parks it. True when this pass changed the delivery.
    func followCampaignResultText(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
    ) async -> Bool {
        let resultID = delivery.currentResultInstructionID.uuidString
        switch await campaignTextHolding(resultID, projectID: delivery.projectID) {
        case .lost:
            await park(campaign, delivery: delivery, detail: Self.campaignTextLostDetail)
            return true
        case let .at(holder) where holder.receipt.intentID != resultID:
            let current = orchestration?.projectLead(for: delivery.projectID)
                .flatMap { $0.sessionID == holder.receipt.target.sessionID ? $0 : nil }
            guard let lead = holder.receipt.projectLead ?? current, lead != delivery.binding,
                  holder.receipt.target.projectID == delivery.projectID else { return false }
            let adopted = Self.adoptingFollowedResult(
                delivery, lead: lead, startedLead: holder.receipt.projectLead == nil,
            )
            await storeAdoptedCampaignDelivery(campaign, from: delivery, to: adopted)
            return true
        case .unsent, .unreadable, .onItsWay, .at:
            return false
        }
    }

    /// The record that holds a campaign text now, or nil while it is unsent, pending, lost or unreadable.
    func campaignTextRecord(_ intentID: String, projectID: ProjectID) async -> NativeInstructionRecord? {
        guard case let .at(record) = await campaignTextHolding(intentID, projectID: projectID) else { return nil }
        return record
    }

    /// Stores an adopted delivery if the stored one is still the one this pass read.
    func storeAdoptedCampaignDelivery(
        _ campaign: ProjectLeadCampaign, from delivery: ProjectLeadCampaign.Delivery,
        to adopted: ProjectLeadCampaign.Delivery,
    ) async {
        guard let controller = orchestration,
              var current = controller.state.projectLeadCampaigns?.first(where: { $0.id == campaign.id }),
              let index = current.deliveries.firstIndex(where: { $0.deliveryID == delivery.deliveryID }),
              current.deliveries[index] == delivery else { return }
        current.deliveries[index] = adopted
        try? await controller.updateProjectLeadCampaign(current)
    }
}
