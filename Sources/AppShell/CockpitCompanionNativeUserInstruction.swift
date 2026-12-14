import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Scope classification is not an execution grant. Companion input retains its device authority below.
    static func isDirectNativeUserInstructionScope(_ scope: String?) -> Bool {
        [
            ProjectLeadBinding.instructionScope,
            ProjectLeadBinding.userInstructionScope,
            CockpitCompanionQueuedInstructions.directScope,
        ].contains(scope ?? "")
    }

    static func companionNativeUserInstructionIsOriginal(_ record: NativeInstructionRecord) -> Bool {
        let receipt = record.receipt
        return receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope
            && receipt.intentID == receipt.receiptID.uuidString && receipt.authorizationID == receipt.intentID
            && record.senderIdentifier == SessionInputSender.user.rawValue
            && receipt.target.engineIdentifier == "codex" && receipt.launchPlan == nil
            && [.waiting, .sending].contains(receipt.phase)
            && receipt.projectLead?.owns(receipt.target) == true
            && receipt.payloadDigest == nativeInstructionPayloadDigest(
                payloadIdentity: CockpitCompanionQueuedInstructions.directScope, text: record.text,
            )
    }

    static func companionNativeUserInstructionMatches(
        _ record: NativeInstructionRecord, original: CompanionSessionBinding,
        authentication: CompanionPayloadAuthentication, now: Date = Date(),
    ) -> Bool {
        let receipt = record.receipt
        guard companionNativeUserInstructionIsOriginal(record), original.isCurrent(now: now),
              authentication.requestID == receipt.receiptID, authentication.authorityGeneration != nil,
              let lead = receipt.projectLead else { return false }
        return lead.id == original.leadBindingID && lead.projectID.rawValue == original.projectID
            && lead.sessionID.rawValue == original.sessionID && lead.accountID.rawValue == original.accountID
            && lead.historyAccountID.rawValue == original.historyAccountID && lead.threadID == original.threadID
            && receipt.dispatchRuntimeRevision == original.frontendGeneration
            && (receipt.observedThreadID == nil || receipt.observedThreadID == original.threadID)
    }

    func requireNativeUserInstructionAuthority(_ receipt: NativeInstructionReceipt) async throws {
        if receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope {
            try await requireCompanionNativeUserInstruction(receipt)
            return
        }
        // Mac messages retain the existing lead-ID authorization; a command ID cannot replace it.
        switch projectLeadInstructionReadiness(receipt) {
        case .ready: break
        case .wait: throw SessionInputNotReady()
        case let .reject(reason):
            if receipt.phase == .waiting {
                try await NativeInstructionJournal.shared.transition(receipt.intentID, to: .rejected, detail: reason)
            }
            throw SessionInputNotWanted()
        }
    }

    func requireCompanionNativeUserInstruction(_ receipt: NativeInstructionReceipt) async throws {
        try CockpitAccountWorkReserve.shared.requireWork(receipt.target.accountID)
        // A message to a lead that was replaced belongs to the project's current lead: no byte may
        // reach the old one, and the hand-over closes this intent first.
        if receipt.projectLead != nil, followsCurrentProjectLead(receipt) {
            throw SessionInputNotReady()
        }
        do { try await validateCompanionNativeUserInstruction(receipt) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // Only a known pre-send failure is rejected. After sending begins the existing transport
            // reconciles unknown and never falls back to typing or replays the original command.
            if receipt.phase == .waiting {
                _ = try await NativeInstructionJournal.shared.transition(
                    receipt.intentID, to: .rejected,
                    detail: "Die ursprüngliche Geräte- oder Zielbindung gilt nicht mehr; kein Versand.",
                    expectedReceipt: receipt,
                )
            }
            throw SessionInputNotWanted()
        }
        try CockpitAccountWorkReserve.shared.requireWork(receipt.target.accountID)
    }

    private func validateCompanionNativeUserInstruction(_ receipt: NativeInstructionReceipt) async throws {
        let execution = try companionNativeUserInstructionExecution(receipt)
        // Reuse the admitted device permit and its fresh original F/B read, including STOP/storage fences.
        try await requireBoundCompanionInstructionExecution(receipt)
        guard try companionNativeUserInstructionExecution(receipt).permit.authentication
            == execution.permit.authentication else { throw SessionInputNotWanted() }
    }

    /// The native target read also awaits. Check expiry, registry and reserve again after that read.
    func requireCompanionNativeUserInstructionFence(_ receipt: NativeInstructionReceipt) throws {
        // A copy handed to a new lead is typed only while its device grant holds (`forwardedDeviceCopyReadiness`).
        if forwardedDeviceCopyReadiness(receipt) != nil {
            throw SessionInputNotWanted()
        }
        guard receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope else { return }
        _ = try companionNativeUserInstructionExecution(receipt)
        try CockpitAccountWorkReserve.shared.requireWork(receipt.target.accountID)
    }

    private func companionNativeUserInstructionExecution(
        _ receipt: NativeInstructionReceipt,
    ) throws -> CockpitCompanionExecution {
        let journal = NativeInstructionJournal.shared
        let bridge = CockpitCompanion.shared.bridge
        guard let record = journal.records[receipt.intentID], record.receipt == receipt,
              let original = bridge.originalTargetBinding(of: receipt.receiptID),
              let execution = CockpitCompanionExecutionRegistry.operation(for: receipt.intentID),
              execution.requiredLevel >= .steer,
              execution.target?.id.rawValue == original.sessionID,
              execution.target?.effectiveHistoryAccountID.rawValue == original.historyAccountID,
              execution.validateNativeBinding != nil,
              Self.companionNativeUserInstructionMatches(
                  record, original: original, authentication: execution.permit.authentication,
              ),
              execution.allows(receipt) else { throw SessionInputNotWanted() }
        return execution
    }
}
