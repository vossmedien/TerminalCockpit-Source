import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

enum CampaignFinalAnswerDisposition: Equatable {
    case awaitWorkers
    case park

    static func malformedFinal(hasOpenDuties: Bool, predatesReportedWorker: Bool) -> Self {
        hasOpenDuties || predatesReportedWorker ? .awaitWorkers : .park
    }

    static func missingTimestampMayBeInterim(hasReportedWorkerEvidence: Bool) -> Bool {
        hasReportedWorkerEvidence
    }
}

@MainActor
private enum LeadCampaignObservation {
    static let retryInterval: TimeInterval = 10
    static var attempts: [String: Date] = [:], parsed: [String: ProjectLeadCampaignResult] = [:],
               interim = Set<String>(), rejected = Set<String>()

    static func mayRead(_ key: String, now: Date = Date()) -> Bool {
        guard parsed[key] == nil, !interim.contains(key), !rejected.contains(key) else { return false }
        guard attempts[key].map({ now.timeIntervalSince($0) >= retryInterval }) ?? true else { return false }
        attempts[key] = now
        return true
    }

    static func discard(_ key: String) {
        attempts[key] = nil
        parsed[key] = nil
        interim.remove(key)
        rejected.remove(key)
    }
}

extension CockpitRootView {
    func consumeProjectLeadNativeCampaignResults() async {
        guard let controller = orchestration else { return }
        for snapshot in controller.state.projectLeadCampaigns ?? []
            where snapshot.status == .active || snapshot.status == .parked {
            for candidate in snapshot.deliveries
                where candidate.status == .dispatched || Self.isRecoverablyParked(candidate) {
                guard let campaign = controller.state.projectLeadCampaigns?.first(where: { $0.id == snapshot.id }),
                      let delivery = campaign.deliveries.first(where: { $0.deliveryID == candidate.deliveryID }),
                      campaign.status == .active || campaign.status == .parked,
                      delivery.status == .dispatched || Self.isRecoverablyParked(delivery) else { continue }
                await consumeProjectLeadNativeCampaignResult(campaign, delivery: delivery)
            }
        }
    }

    private func consumeProjectLeadNativeCampaignResult(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
    ) async {
        guard let binding = delivery.binding,
              let record = await campaignResultRecord(campaign, delivery: delivery, binding: binding)
        else { return }
        let receipt = record.receipt
        guard receipt.projectLead == binding, receipt.target.projectID == delivery.projectID,
              receipt.target.sessionID == binding.sessionID, receipt.target.accountID == binding.accountID,
              receipt.target.threadID == binding.threadID || receipt.observedThreadID == binding.threadID,
              receipt.nativeTurnID != nil, validProjectLeadChat(binding) else { return }
        let key = "\(receipt.intentID)|\(receipt.revision)|\(receipt.nativeTurnID ?? "")"
        if LeadCampaignObservation.interim.contains(key) {
            if await !campaignHasOpenDuties(campaign, delivery: delivery, binding: binding) {
                await renewProjectLeadCampaignResultRequest(campaign, delivery: delivery, binding: binding)
                LeadCampaignObservation.discard(key)
            }
            return
        }
        if let cached = LeadCampaignObservation.parsed[key] {
            if await consumeProjectLeadCampaignResult(cached) == .acknowledged {
                LeadCampaignObservation.discard(key)
            }
            return
        }
        guard LeadCampaignObservation.mayRead(key) else { return }
        await readProjectLeadNativeCampaignResult(
            campaign,
            delivery: delivery,
            binding: binding,
            receipt: receipt,
            key: key,
        )
    }

    /// The delivery's result instruction, read at the copy when it followed a lead change (#17 option 1);
    /// nil while there is nothing to read. An unsent one is asked again while the section is parked.
    private func campaignResultRecord(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) async -> NativeInstructionRecord? {
        let resultID = delivery.currentResultInstructionID.uuidString
        switch await campaignTextHolding(resultID, projectID: delivery.projectID) {
        case let .at(found):
            return found
        case .unsent:
            if Self.isRecoverablyParked(delivery) {
                await queueParkedProjectLeadResult(campaign, delivery: delivery, binding: binding)
            }
            return nil
        case .unreadable, .onItsWay, .lost:
            return nil
        }
    }

    private func readProjectLeadNativeCampaignResult(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
        binding: ProjectLeadBinding, receipt: NativeInstructionReceipt, key: String,
    ) async {
        guard let native = try? await readProjectLeadReply(receipt, binding: binding),
              native.lookup == .found, native.status == .completed else { return }
        guard native.threadID == binding.threadID, native.turnID == receipt.nativeTurnID,
              native.answerCoverage == .explicitFinal, !native.answerClipped, let text = native.answer,
              let envelope = try? ProjectLeadCampaignResultEnvelope.decodeFinalText(text) else {
            switch await CampaignFinalAnswerDisposition.malformedFinal(
                hasOpenDuties: campaignHasOpenDuties(campaign, delivery: delivery, binding: binding),
                predatesReportedWorker: finalMayPrecedeCampaignWorkerReport(
                    campaign, delivery: delivery, binding: binding, completedAt: native.completedAt,
                ),
            ) {
            case .awaitWorkers: LeadCampaignObservation.interim.insert(key)
            case .park:
                LeadCampaignObservation.rejected.insert(key)
                await park(
                    campaign,
                    delivery: delivery,
                    detail: "Gebundene Lead-Antwort enthält kein vollständiges Kampagnenergebnis; kein Folgestart.",
                )
            }
            return
        }
        guard let current = try? await NativeInstructionJournal.shared.lookup(receipt.intentID),
              current.receipt == receipt, validProjectLeadChat(binding) else { return }
        let result = ProjectLeadCampaignResult(
            campaignRequestID: envelope.campaignRequestID, deliveryID: envelope.deliveryID,
            projectID: delivery.projectID,
            sourceSessionID: binding.sessionID, sourceAccountID: binding.accountID, sourceThreadID: binding.threadID,
            campaignInstructionIntentID: envelope.campaignInstructionIntentID,
            resultInstructionIntentID: envelope.resultInstructionIntentID,
            outcome: envelope.outcome, summary: envelope.summary, path: envelope.path, nextStep: envelope.nextStep,
            createdAt: native.completedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? native.observedAt,
        )
        LeadCampaignObservation.parsed[key] = result
        if await consumeProjectLeadCampaignResult(result) == .acknowledged {
            LeadCampaignObservation.discard(key)
        }
    }

    private func campaignHasOpenDuties(
        _: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) async -> Bool {
        guard let intentID = delivery.instructionIntentID,
              let record = try? await NativeInstructionJournal.shared.lookup(intentID) else { return true }
        let parents = await campaignWorkSessions(delivery, binding: binding)
        return campaignHasOpenDuties(parents: parents, since: record.receipt.queuedAt)
    }

    /// After restart, current worker state alone cannot classify an old final answer. A report
    /// observed after that turn proves it was interim. Without a turn timestamp, only a reported
    /// worker is enough evidence to keep a malformed final answer as an interim response.
    private func finalMayPrecedeCampaignWorkerReport(
        _: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
        binding: ProjectLeadBinding, completedAt: Int64?,
    ) async -> Bool {
        guard let intentID = delivery.instructionIntentID,
              let record = try? await NativeInstructionJournal.shared.lookup(intentID) else { return false }
        let parents = await campaignWorkSessions(delivery, binding: binding)
        let reportedWorkers = CockpitWorkerLinks.shared.links.values.filter { link in
            parents.contains(link.parent) && link.startedAt >= record.receipt.queuedAt && link.reported
        }
        guard let completedAt else {
            return CampaignFinalAnswerDisposition.missingTimestampMayBeInterim(
                hasReportedWorkerEvidence: !reportedWorkers.isEmpty,
            )
        }
        let finalAt = Date(timeIntervalSince1970: TimeInterval(completedAt))
        return reportedWorkers.contains { link in
            link.reportedAt.map { finalAt < $0 } ?? true
        }
    }

    private func renewProjectLeadCampaignResultRequest(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) async {
        guard let controller = orchestration,
              await !campaignHasOpenDuties(campaign, delivery: delivery, binding: binding),
              let current = controller.state.projectLeadCampaigns?.first(where: { $0.id == campaign.id }),
              let index = current.deliveries.firstIndex(where: { $0.deliveryID == delivery.deliveryID }),
              current.deliveries[index].binding == binding,
              current.deliveries[index].currentResultInstructionID == delivery.currentResultInstructionID,
              current.deliveries[index].status == delivery.status,
              Self.mayConsumeCampaignResult(current, delivery: current.deliveries[index]) else { return }
        var updated = current
        let wasParked = Self.isRecoverablyParked(updated.deliveries[index])
        updated.deliveries[index].renewResultInstructionID()
        if !wasParked {
            updated.deliveries[index].detail = "Zwischenantwort vor Worker-Rückgaben; neuer Ergebnisauftrag folgt."
        }
        guard await (try? controller.updateProjectLeadCampaign(updated)) != nil else { return }
        if wasParked {
            await queueParkedProjectLeadResult(updated, delivery: updated.deliveries[index], binding: binding)
        }
    }

    private func queueParkedProjectLeadResult(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery, binding: ProjectLeadBinding,
    ) async {
        guard let current = orchestration?.state.projectLeadCampaigns?.first(where: { $0.id == campaign.id }),
              let bound = current.deliveries.first(where: { $0.deliveryID == delivery.deliveryID }),
              bound == delivery, Self.isRecoverablyParked(bound), validProjectLeadChat(binding) else { return }
        let outcome = await sendProjectLeadMessage(
            projectLeadCampaignResultBrief(campaign: current, delivery: bound, binding: binding),
            binding: binding, requestID: bound.currentResultInstructionID,
        )
        if case let .failed(detail) = outcome {
            // A thread/account mutation can reject this attempt without changing the original lead.
            // Keep the durable parked marker so the same instruction can be retried afterward.
            if validProjectLeadChat(binding) {
                return
            }
            await park(current, delivery: bound, detail: detail)
        }
    }
}
