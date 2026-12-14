import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Reserve a user's queued CLI instruction in the coordinator's existing journal. The
    /// preparing state is durable and never selected by the coordinator's proposal dispatcher.
    func prepareQueuedUserInstruction(
        taskID: OrchestrationTaskID, text: String, actionID: UUID,
    ) async throws -> String {
        let proposal = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(6000))
        guard !proposal.isEmpty,
              let task = state.tasks.first(where: { $0.id == taskID && !$0.isArchived }),
              let target = task.responsibleSession, contexts[target]?.usesTerminalInput == true
        else { throw OrchestrationError.permissionChanged }
        if let existing = state.journal.first(where: { $0.actionID == actionID }) {
            guard existing.taskID == taskID, existing.proposal == proposal,
                  existing.target == target, existing.inReplyTo == actionID,
                  existing.actionKind == .userReply, existing.deliveryState == .preparingDelivery,
                  let instruction = existing.deliveredInstruction
            else { throw OrchestrationError.permissionChanged }
            try await authorizeQueuedUserInstruction(actionID: actionID)
            return instruction
        }
        var decision = OrchestrationDecision(
            actionID: actionID, taskID: taskID, target: target,
            sourceRevision: task.snapshot.revision, taskInstructionRevision: task.instructionRevision,
            policyRevision: state.settings.policy.version, mode: state.settings.mode, proposal: proposal,
            reason: String(localized: "Direkte Antwort aus dem Cockpit.", bundle: .main),
            configuredProvider: task.snapshot.configuredProvider,
            deliveryState: .preparingDelivery, createdAt: Date(), updatedAt: Date(),
        )
        decision.actionKind = .userReply
        decision.inReplyTo = actionID
        decision.deliveredInstruction = try Self.deliveryInstruction(task: task, decision: decision)
        state.journal.append(decision)
        do {
            try await authorizeQueuedUserInstruction(actionID: actionID)
            for index in state.journal.indices where state.journal[index].taskID == taskID
                && state.journal[index].deliveryState == .proposed {
                state.journal[index].deliveryState = .superseded
            }
            try await persist()
            try await authorizeQueuedUserInstruction(actionID: actionID)
            return decision.deliveredInstruction ?? proposal
        } catch {
            changeDecision(actionID) { $0.deliveryState = .cancelled; $0.outcome = error.localizedDescription }
            try? await persist()
            throw error
        }
    }

    /// Renew the coordinator's access, policy, task and context fences after the fresh quota
    /// read. AppShell separately checks the persisted native target, runtime and manual input.
    func authorizeQueuedUserInstruction(actionID: UUID) async throws {
        let (decision, task, context) = try queuedUserInstruction(actionID)
        guard await quotaAllows(decision.target.accountID) else { throw OrchestrationError.quotaRestricted }
        let (_, _, freshContext) = try queuedUserInstruction(actionID)
        guard context == freshContext else { throw OrchestrationError.permissionChanged }
        try requirePermission(decision, task: task, generation: generation, userInitiated: true)
    }

    /// Observe a native receipt; this never submits or retries input. Old unscoped unknown
    /// attempts are excluded, and a real unknown can be reconciled only by its own receipt.
    func settleQueuedUserInstruction(actionID: UUID, receipt: NativeInstructionReceipt) async {
        guard let decision = state.journal.first(where: { $0.actionID == actionID }),
              decision.actionKind == .userReply, decision.inReplyTo == actionID,
              receipt.intentID == actionID.uuidString, receipt.authorizationID == actionID.uuidString,
              receipt.authorizationScope == "companion-instruction",
              receipt.target.sessionID == decision.target.sessionID,
              receipt.target.projectID == decision.target.projectID,
              receipt.target.accountID == decision.target.accountID,
              decision.target.threadID == nil ? receipt.target.threadID == nil
              : (receipt.target.threadID ?? receipt.observedThreadID) == decision.target.threadID
        else { return }
        let next = Self.queuedDeliveryState(receipt.phase)
        // Native receipts advance monotonically. A final decision cannot be moved backwards
        // by an old tick, and unknown never returns to a state that permits transport input.
        guard !decision.deliveryState.isResolved,
              ![.accepted, .effective].contains(decision.deliveryState),
              decision.deliveryState != .sending || next != .preparingDelivery,
              decision.deliveryState != .unknown || [.accepted, .unknown, .failed].contains(next)
        else { return }
        if next == .accepted {
            settleAcceptedQueuedInstruction(decision, receipt: receipt)
        } else if next != decision.deliveryState || receipt.detail != decision.outcome {
            changeDecision(actionID) { $0.deliveryState = next; $0.outcome = receipt.detail }
        } else {
            return
        }
        do { try await persist() } catch { fail(error) }
    }

    private func queuedUserInstruction(
        _ actionID: UUID,
    ) throws -> (OrchestrationDecision, OrchestrationTask, OrchestrationSessionContext) {
        guard let decision = state.journal.first(where: { $0.actionID == actionID }),
              decision.actionKind == .userReply, decision.inReplyTo == actionID,
              [.preparingDelivery, .sending].contains(decision.deliveryState),
              decision.policyRevision == state.settings.policy.version,
              let task = state.tasks.first(where: { $0.id == decision.taskID && !$0.isArchived }),
              task.responsibleSession == decision.target,
              decision.taskInstructionRevision == task.instructionRevision,
              state.settings.enabled, state.settings.mode != .observe, !isPaused,
              state.settings.selectedSessions.contains(decision.target),
              decision.target.threadID != state.settings.orchestratorThreadID,
              let context = contexts[decision.target], context.usesTerminalInput
        else { throw OrchestrationError.permissionChanged }
        return (decision, task, context)
    }

    private static func queuedDeliveryState(_ phase: NativeInstructionReceipt.Phase) -> OrchestrationDeliveryState {
        switch phase {
        case .waiting: .preparingDelivery
        case .sending, .submitted: .sending
        case .accepted, .resultSubmitted, .verified: .accepted
        case .unknown: .unknown
        case .failed, .rejected: .failed
        }
    }

    private func settleAcceptedQueuedInstruction(_ decision: OrchestrationDecision, receipt: NativeInstructionReceipt) {
        let native = OrchestrationDeliveryReceipt(
            turnID: receipt.nativeTurnID ?? decision.actionID.uuidString,
            recipient: receipt.target.engineIdentifier == "claude" ? "Claude" : "Codex",
            hasTurnID: receipt.nativeTurnID != nil,
        )
        if state.tasks.first(where: { $0.id == decision.taskID })?.responsibleSession == decision.target {
            recordReceipt(native, decision: decision)
            changeDecision(decision.actionID) { $0.responseTurnID = receipt.nativeTurnID }
        } else {
            changeDecision(decision.actionID) {
                $0.deliveryState = .superseded
                $0.responseTurnID = receipt.nativeTurnID
                $0.outcome = native.outcome
            }
        }
        if state.journal.first(where: { $0.actionID == decision.actionID })?.deliveryState == .accepted,
           let index = state.tasks.firstIndex(where: { $0.id == decision.taskID && !$0.isArchived }) {
            if state.tasks[index].snapshot
                .status == .decisionRequired {
                state.tasks[index].snapshot.status = .working
            }
            if state.tasks[index].snapshot.blocker?
                .kind == .userDecision {
                state.tasks[index].snapshot.blocker = nil
            }
        }
    }
}
