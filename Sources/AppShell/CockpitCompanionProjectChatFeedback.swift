import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Recover original bound commands even when an older host never registered their watcher.
    /// This only publishes journal proof; it does not reconnect, authorize or send native input.
    func refreshBoundCompanionProjectFeedback() {
        for record in NativeInstructionJournal.shared.records.values
            where record.receipt.projectLead != nil
            && record.receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope {
            _ = settleBoundCompanionProjectInstruction(record.receipt.receiptID, receipt: record.receipt.receiptID)
        }
    }

    func settleBoundCompanionProjectInstruction(_ commandID: UUID, receipt: UUID) -> Bool {
        let bridge = CockpitCompanion.shared.bridge
        guard let original = bridge.originalTargetBinding(of: commandID), original.leadBindingID != nil,
              let native = nativeInstructionReceipt(intentID: commandID.uuidString), native.receiptID == receipt,
              let feedback = Self.boundCompanionProjectFeedback(native, original: original) else { return false }
        if bridge.originalBoundReceipt(of: commandID, binding: original) != feedback.receipt {
            _ = bridge.settleWaitingCommand(
                commandID, reason: feedback.reason, detail: feedback.detail, receipt: feedback.receipt,
            )
        }
        guard bridge.originalBoundReceipt(of: commandID, binding: original) == feedback.receipt else { return true }
        CockpitCompanionQueuedInstructions.forget(commandID)
        CockpitCompanionExecutionRegistry.release(commandID.uuidString)
        return true
    }

    /// Historical delivery proof keeps the admitted F/B binding even after its lease expires.
    /// Fresh F/B validation remains mandatory for reply reads and every subsequent native effect.
    static func boundCompanionProjectFeedback(
        _ native: NativeInstructionReceipt, original: CompanionSessionBinding,
    ) -> CompanionCommandResult? {
        guard original.isValid, native.intentID == native.receiptID.uuidString,
              native.authorizationID == native.intentID,
              native.authorizationScope == CockpitCompanionQueuedInstructions.directScope,
              // A message the project's lead handed on is no refusal at the lead it left.
              native.forwardedTo == nil,
              native.target.engineIdentifier == "codex", native.launchPlan == nil,
              let lead = native.projectLead, lead.owns(native.target), lead.id == original.leadBindingID,
              lead.projectID.rawValue == original.projectID, lead.sessionID.rawValue == original.sessionID,
              lead.accountID.rawValue == original.accountID,
              lead.historyAccountID.rawValue == original.historyAccountID, lead.threadID == original.threadID,
              native.dispatchRuntimeRevision == original.frontendGeneration,
              native.observedThreadID == nil || native.observedThreadID == original.threadID,
              [.accepted, .resultSubmitted, .verified, .unknown, .rejected, .failed].contains(native.phase)
        else { return nil }
        let accepted = [.accepted, .resultSubmitted, .verified].contains(native.phase)
        guard !accepted || (native.nativeTurnID?.isEmpty == false && native.observedThreadID == original.threadID)
        else { return nil }
        var proof = CockpitCompanionProjectDetails.receipt(native, commandID: native.receiptID, target: original)
        proof.acceptedAt = native.queuedAt
        let reason: CompanionCommandResult.Reason? = accepted ? nil
            : native.phase == .rejected ? .notPermitted : native.phase == .failed ? .failed : .alreadyProcessed
        return .init(
            commandID: native.receiptID, outcome: accepted ? .executed : .rejected, reason: reason,
            handledAt: native.updatedAt, detail: native.detail, receipt: proof, targetBinding: original,
        )
    }

    /// A user message that waited at a lead which is being replaced is settled by the hand-over, not
    /// as a refusal at the lead it left. The hand-over names the lead that took the message over.
    static func companionHandOverIsNoRefusal(
        _ receipt: NativeInstructionReceipt, route: CockpitProjectLeadInputRoute,
    ) -> Bool {
        receipt.projectLead != nil && (receipt.forwardedTo != nil || route != .stays)
    }

    /// True while this companion command belongs to the project-lead hand-over, so no generic
    /// "dropped" or "refused" report may speak for it. Its watch follows the receipt at the new lead.
    func handlesCompanionProjectInstructionHandOver(_ commandID: UUID, receipt: UUID) -> Bool {
        let native = NativeInstructionJournal.shared.records.values
            .first { $0.receipt.receiptID == receipt }?.receipt
            ?? nativeInstructionReceipt(intentID: commandID.uuidString)
        guard let native, Self.companionHandOverIsNoRefusal(native, route: projectLeadInputRoute(native))
        else { return false }
        if native.forwardedTo != nil {
            reportForwardedCompanionInstruction(native, destination: native.forwardedTo)
        }
        return true
    }

    func settleFirstCompanionProjectInstruction(_ commandID: UUID, receipt: UUID) -> Bool {
        let bridge = CockpitCompanion.shared.bridge
        // A first start is watched under its assignment; a message to an existing lead under its own receipt.
        guard let request = bridge.originalProjectRequest(of: commandID),
              receipt == request.assignmentID else { return false }
        if let proof = bridge.originalProjectReceipt(of: commandID),
           ["accepted", "resultSubmitted", "verified", "rejected", "failed"].contains(proof.phase) {
            CockpitCompanionQueuedInstructions.forget(commandID)
            CockpitCompanionExecutionRegistry.release(commandID.uuidString)
            return true
        }
        let assignments = (orchestration?.state.settings.projectLeadAssignments ?? [])
            .filter { $0.id == request.assignmentID && $0.projectID.rawValue == request.projectID }
        if assignments.count == 1, assignments.first?.provisioning?.requestID == commandID,
           let native = nativeInstructionReceipt(intentID: request.assignmentID.uuidString),
           native.receiptID == receipt, native.receiptID == request.assignmentID,
           native.authorizationScope == ProjectLeadAssignment.instructionScope,
           native.target.projectID.rawValue == request.projectID,
           native.target.sessionID.rawValue == request.assignmentID,
           native.launchPlan?.workingDirectory == request.projectPath,
           [.failed, .rejected].contains(native.phase),
           bridge.settleWaitingCommand(
               commandID, reason: native.phase == .rejected ? .notPermitted : .failed, detail: native.detail,
           ) {
            CockpitCompanionQueuedInstructions.forget(commandID)
            CockpitCompanionExecutionRegistry.release(commandID.uuidString)
        }
        return true
    }
}
