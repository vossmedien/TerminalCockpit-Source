import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

@MainActor
private enum LeadCampaignObservation {
    static let retryInterval: TimeInterval = 10
    static var attempts: [String: Date] = [:], parsed: [String: ProjectLeadCampaignResult] = [:],
               rejected = Set<String>()

    static func mayRead(_ key: String, now: Date = Date()) -> Bool {
        guard parsed[key] == nil, !rejected.contains(key) else { return false }
        guard attempts[key].map({ now.timeIntervalSince($0) >= retryInterval }) ?? true else { return false }
        attempts[key] = now
        return true
    }

    static func discard(_ key: String) {
        attempts[key] = nil
        parsed[key] = nil
        rejected.remove(key)
    }
}

extension CockpitRootView {
    /// Campaign results are accepted only from a bound lead. A completed native turn is never authority.
    func consumeProjectLeadCampaignResults() async {
        let inbox = DelegationInbox.standard
        let reports = await Task.detached(priority: .utility) { inbox.pendingProjectLeadCampaignResults() }.value
        for report in reports where await consumeProjectLeadCampaignResult(report.result) == .acknowledged {
            try? inbox.acknowledgeProjectLeadCampaignResult(report)
        }
        await consumeProjectLeadCampaignMessageResults()
        await consumeProjectLeadNativeCampaignResults()
    }

    enum CampaignResultConsumption { case acknowledged, hold }

    func consumeProjectLeadCampaignResult(_ result: ProjectLeadCampaignResult) async
        -> CampaignResultConsumption {
        guard let controller = orchestration,
              let campaign = controller.state.projectLeadCampaigns?.first(where: {
                  $0.originalRequestID == result.campaignRequestID
              }), let delivery = campaign.deliveries.first(where: { $0.deliveryID == result.deliveryID }) else {
            return .hold
        }
        guard let binding = delivery.binding, await !campaignResultAwaitsFollow(result, delivery: delivery) else {
            return .hold
        }
        guard let campaignRecord = await verifiedCampaignResultInstruction(result, delivery: delivery, binding: binding)
        else { return await unverifiedCampaignResult(result, campaign: campaign, delivery: delivery, binding: binding) }
        let stored = ProjectLeadCampaign.Delivery.Result(
            outcome: result.outcome, summary: result.summary, path: result.path, nextStep: result.nextStep,
            reportedAt: result.createdAt,
        )
        if delivery.status == .completed {
            return delivery.result == stored ? .acknowledged : .hold
        }
        guard Self.mayConsumeCampaignResult(campaign, delivery: delivery) else { return .hold }
        guard result.outcome == .success else {
            await park(
                campaign,
                delivery: delivery,
                detail: "Projekt-Lead meldete \(result.outcome.title); kein Folgestart.",
            )
            return .acknowledged
        }
        let parents = await campaignWorkSessions(delivery, binding: binding)
        guard !campaignHasOpenDuties(parents: parents, since: campaignRecord.receipt.queuedAt) else { return .hold }
        return await completeProjectLeadCampaignDelivery(campaign, delivery: delivery, binding: binding, stored: stored)
    }

    /// A stale answer to a renewed identity is acknowledged; any other unverifiable result parks the section.
    private func unverifiedCampaignResult(
        _ result: ProjectLeadCampaignResult, campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
        binding: ProjectLeadBinding,
    ) async -> CampaignResultConsumption {
        if await isSupersededProjectLeadCampaignResult(result, delivery: delivery, binding: binding) {
            return .acknowledged
        }
        guard campaign.status == .active, delivery.status != .completed else { return .hold }
        await park(
            campaign,
            delivery: delivery,
            detail: "Gebundenes Kampagnenergebnis konnte nicht gegen Originalbelege geprüft werden.",
        )
        return .acknowledged
    }

    private func verifiedCampaignResultInstruction(
        _ result: ProjectLeadCampaignResult, delivery: ProjectLeadCampaign.Delivery,
        binding: ProjectLeadBinding,
    ) async -> NativeInstructionRecord? {
        guard delivery.projectID == result.projectID,
              result.sourceSessionID == binding.sessionID, result.sourceAccountID == binding.accountID,
              result.sourceThreadID == binding.threadID,
              result.campaignInstructionIntentID == delivery.instructionIntentID,
              result.resultInstructionIntentID
              ==
              (delivery.resultInstructionID ?? ProjectLeadCampaign
                  .resultInstructionID(deliveryID: delivery.deliveryID)).uuidString,
              validProjectLeadChat(binding),
              let campaignRecord = try? await NativeInstructionJournal.shared
              .lookup(result.campaignInstructionIntentID),
              campaignRecord.receipt.target.projectID == delivery.projectID,
              // The brief is at this lead, or the result instruction followed it here (#17 option 1).
              await campaignSectionReached(binding, brief: campaignRecord.receipt, delivery: delivery),
              let resultRecord = await campaignTextRecord(
                  result.resultInstructionIntentID, projectID: delivery.projectID,
              ),
              // The reporting caller is the current binding; the earlier prompts may predate a proven move.
              Self.campaignText(resultRecord.receipt, isAt: binding) else {
            return nil
        }
        return campaignRecord
    }

    /// A result prompt can already be queued when an interim native answer rotates its ID.
    /// Consume that original, fully bound reply as stale; only the renewed ID may complete the delivery.
    private func isSupersededProjectLeadCampaignResult(
        _ result: ProjectLeadCampaignResult, delivery: ProjectLeadCampaign.Delivery,
        binding: ProjectLeadBinding,
    ) async -> Bool {
        guard let resultID = UUID(uuidString: result.resultInstructionIntentID),
              delivery.supersededResultInstructionIDs.contains(resultID),
              result.campaignInstructionIntentID == delivery.instructionIntentID,
              result.sourceSessionID == binding.sessionID, result.sourceAccountID == binding.accountID,
              result.sourceThreadID == binding.threadID,
              let record = await campaignTextRecord(resultID.uuidString, projectID: delivery.projectID)
        else { return false }
        return Self.campaignText(record.receipt, isAt: binding)
            && record.receipt.target.projectID == delivery.projectID
            && record.receipt.target.sessionID == binding.sessionID
            && validProjectLeadChat(binding)
    }

    private func completeProjectLeadCampaignDelivery(
        _ campaign: ProjectLeadCampaign, delivery: ProjectLeadCampaign.Delivery,
        binding: ProjectLeadBinding, stored: ProjectLeadCampaign.Delivery.Result,
    ) async -> CampaignResultConsumption {
        guard let controller = orchestration,
              let current = controller.state.projectLeadCampaigns?.first(where: { $0.id == campaign.id }),
              let index = current.deliveries.firstIndex(where: { $0.deliveryID == delivery.deliveryID })
        else { return .hold }
        if current.deliveries[index].status == .completed {
            return current.deliveries[index].result == stored ? .acknowledged : .hold
        }
        guard current.deliveries[index].binding == binding,
              current.deliveries[index].currentResultInstructionID == delivery.currentResultInstructionID,
              Self.mayConsumeCampaignResult(current, delivery: current.deliveries[index]) else { return .hold }
        // The replaced lead's workers count through `campaignHasOpenDuties(parents:)`: they must have
        // reported, but their handback cannot be asked of a lead that is gone (#17 option 1).
        guard let instruction = delivery.instructionIntentID,
              let dispatchedAt = NativeInstructionJournal.shared.records[instruction]?.receipt.queuedAt,
              campaignWorkerHandbacksReceived(binding: binding, since: dispatchedAt, resultAt: stored.reportedAt)
        else { return .hold }
        var updated = current
        updated.deliveries[index].binding = binding
        updated.deliveries[index].result = stored
        updated.deliveries[index].status = .completed
        updated.deliveries[index].detail = nil
        if updated.deliveries.allSatisfy({ $0.status == .completed }) {
            updated.status = .completed
        }
        do {
            try await controller.updateProjectLeadCampaign(updated)
            return .acknowledged
        } catch { return .hold }
    }

    /// Retained lead helpers already expose this tool. Its durable caller tuple, not JSON text,
    /// provides source authority; JSON only transports the fixed campaign result fields.
    private func consumeProjectLeadCampaignMessageResults() async {
        let store = OrchestratorMessageInbox(inbox: .standard)
        let receipts = await Task.detached(priority: .utility) { try? store.receipts() }.value ?? []
        for receipt in receipts where [.queued, .sending].contains(receipt.phase) {
            guard let envelope = try? ProjectLeadCampaignResultEnvelope.decode(receipt.request),
                  UUID(uuidString: receipt.request.id) == UUID(uuidString: envelope.resultInstructionIntentID)
            else { continue }
            let claimed: OrchestratorMessageReceipt
            if receipt.phase == .queued {
                guard let value = try? store.transition(
                    id: receipt.request.id, expected: .queued, to: .sending,
                ) else { continue }
                claimed = value
            } else {
                claimed = receipt
            }
            guard let result = campaignMessageResult(envelope, receipt: claimed) else {
                _ = try? store.transition(
                    id: claimed.request.id, expected: .sending, to: .failed,
                    error: "PROJECT_LEAD_CAMPAIGN_RESULT_BINDING_INVALID",
                )
                continue
            }
            guard await consumeProjectLeadCampaignResult(result) == .acknowledged else { continue }
            _ = try? store.transition(
                id: claimed.request.id, expected: .sending, to: .answered,
                answer: "PROJECT_LEAD_CAMPAIGN_RESULT_CONSUMED",
            )
        }
    }

    private func campaignMessageResult(
        _ envelope: ProjectLeadCampaignResultEnvelope, receipt: OrchestratorMessageReceipt,
    ) -> ProjectLeadCampaignResult? {
        guard let campaign = orchestration?.state.projectLeadCampaigns?.first(where: {
            $0.originalRequestID == envelope.campaignRequestID
        }), let delivery = campaign.deliveries.first(where: { $0.deliveryID == envelope.deliveryID }),
        let binding = delivery.binding, envelope.projectID == delivery.projectID.rawValue,
        receipt.request.caller.isManaged,
        receipt.request.caller.sessionID == binding.sessionID.rawValue.uuidString.lowercased(),
        receipt.request.caller.accountID == binding.accountID.rawValue.uuidString.lowercased(),
        receipt.request.caller.threadID == binding.threadID else {
            return nil
        }
        let sourcePath = URL(fileURLWithPath: projectLeadSession(binding)?.path ?? "")
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard receipt.request.caller.cwd == sourcePath else { return nil }
        return .init(
            campaignRequestID: envelope.campaignRequestID, deliveryID: envelope.deliveryID,
            projectID: delivery.projectID, sourceSessionID: binding.sessionID, sourceAccountID: binding.accountID,
            sourceThreadID: binding.threadID, campaignInstructionIntentID: envelope.campaignInstructionIntentID,
            resultInstructionIntentID: envelope.resultInstructionIntentID, outcome: envelope.outcome,
            summary: envelope.summary, path: envelope.path, nextStep: envelope.nextStep,
            createdAt: receipt.acceptedAt,
        )
    }
}
