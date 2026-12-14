import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

/// Instructions from the iPhone and the words the phone shows when a command did not go through.
extension CockpitRootView {
    /// The phone's verdict for an answer that did not go in, with its reason: an answer still on its
    /// way or given already is no error, and a route that is gone cannot be retried.
    func verdict(for commandID: UUID) -> CompanionCommandResult.Reason {
        let failure = CockpitQuestionDelivery.take(commandID)
        if let failure {
            explain(commandID, failure.text)
        }
        return switch failure?.kind {
        case .handled: .alreadyProcessed
        case .gone: .targetGone
        default: .failed
        }
    }

    func explain(_ commandID: UUID, _ detail: String) {
        CockpitCompanion.shared.bridge.explainCommand(commandID, detail)
    }

    static let questionGone = String(
        localized: "Die Frage ist am Mac nicht mehr offen, vermutlich schon beantwortet.", bundle: .main,
    )
    static let deliveryUnclear = String(
        localized: "Zustellung unklar: Die Session hat den Empfang noch nicht bestätigt. Bitte dort prüfen.",
        bundle: .main,
    )
    static let supervisionChanged = String(
        localized: "Die Session wird am Mac gerade neu verbunden. Nicht gesendet; bitte gleich erneut senden.",
        bundle: .main,
    )
    static let pageChanged = String(
        localized: "Die Auswahl im Terminal hat sich inzwischen geändert; bitte die aktuelle Frage beantworten.",
        bundle: .main,
    )

    /// A supervised session outside "observe" receives it through the coordinator's guarded
    /// delivery; any other running session gets it typed in, as if entered at the Mac. While its
    /// agent works, the text waits in the session's input queue instead of failing after five
    /// minutes; the phone shows "wartet auf freie Eingabe" without a retry, and learns later
    /// whether it went in (`settleQueuedCompanionInstructions`).
    func instructFromCompanion(
        _ session: WorkspaceSession, text: String, commandID: UUID, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent else { return .notPermitted }
        let prepared = await prepareCompanionInstructionSession(session, execution: execution)
        let session: WorkspaceSession
        switch prepared {
        case let .ready(current): session = current
        case let .refused(reason, detail):
            explain(commandID, detail)
            return reason
        }
        guard execution.isCurrent else { return .notPermitted }
        if let orchestration, orchestration.state.settings.mode != .observe,
           let task = orchestration.state.tasks.first(where: {
               !$0.isArchived && $0.responsibleSession?.sessionID == session.id
           }) {
            if let context = orchestration.currentContext(forSession: session.id), context.usesTerminalInput {
                return await queueSupervisedCompanionInstruction(
                    session, text: text, commandID: commandID, taskID: task.id, controller: orchestration,
                    execution: execution,
                )
            }
            await orchestration.instruct(
                taskID: task.id,
                text: text,
                actionID: commandID,
                authorize: execution.authorize,
            )
            guard let decision = orchestration.state.journal.first(where: { $0.actionID == commandID }) else {
                return .failed
            }
            return companionDecisionVerdict(decision, commandID)
        }
        return await queueDirectCompanionInstruction(session, text: text, commandID: commandID, execution: execution)
    }

    private func queueDirectCompanionInstruction(
        _ session: WorkspaceSession, text: String, commandID: UUID, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        do {
            try CockpitCompanionExecutionRegistry.bind(execution, to: commandID.uuidString)
            configureCompanionInstructionAuthorization()
            let receipt = await enqueueNativeInstruction(
                intentID: commandID.uuidString, payloadIdentity: CockpitCompanionQueuedInstructions.directScope,
                text: text, into: session, authorizationID: commandID.uuidString,
                authorizationScope: CockpitCompanionQueuedInstructions.directScope,
            )
            CockpitCompanionQueuedInstructions.watch(commandID, receipt: receipt.receiptID)
            return companionInstructionVerdict(.init(receipt: receipt), commandID)
        } catch { return .notPermitted }
    }

    private func queueSupervisedCompanionInstruction(
        _ session: WorkspaceSession, text: String, commandID: UUID, taskID: OrchestrationTaskID,
        controller: OrchestrationController, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        configureCompanionInstructionAuthorization()
        // A journal decision predating this queue is never converted into a fresh sending intent.
        if let decision = controller.state.journal.first(where: { $0.actionID == commandID }) {
            if let receipt = nativeInstructionReceipt(intentID: commandID.uuidString),
               Self.isQueuedCompanionInstruction(decision, receipt: receipt) {
                return companionInstructionVerdict(.init(receipt: receipt), commandID)
            }
            return companionDecisionVerdict(decision, commandID)
        }
        guard let context = controller.currentContext(forSession: session.id),
              companionInstructionContextIsCurrent(session, context: context, controller: controller) else {
            explain(commandID, Self.supervisionChanged)
            return .targetGone
        }
        do {
            try execution.require()
            let instruction = try await controller.prepareQueuedUserInstruction(
                taskID: taskID, text: text, actionID: commandID,
            )
            guard execution.isCurrent, companionInstructionContextIsCurrent(
                session,
                context: context,
                controller: controller,
            ) else {
                explain(commandID, Self.supervisionChanged)
                return .targetGone
            }
            try CockpitCompanionExecutionRegistry.bind(execution, to: commandID.uuidString)
            let receipt = await enqueueNativeInstruction(
                intentID: commandID.uuidString, payloadIdentity: CockpitCompanionQueuedInstructions.authorizationScope,
                text: instruction, into: session, authorizationID: commandID.uuidString,
                authorizationScope: CockpitCompanionQueuedInstructions.authorizationScope,
            )
            return await settleSupervisedCompanionInstruction(receipt, commandID: commandID, controller: controller)
        } catch {
            explain(commandID, error.localizedDescription)
            return .failed
        }
    }

    private func settleSupervisedCompanionInstruction(
        _ receipt: NativeInstructionReceipt, commandID: UUID, controller: OrchestrationController,
    ) async -> CompanionCommandResult.Reason? {
        if nativeInstructionReceipt(intentID: commandID.uuidString) == receipt {
            CockpitCompanionQueuedInstructions.watch(commandID, receipt: receipt.receiptID)
        }
        await controller.settleQueuedUserInstruction(actionID: commandID, receipt: receipt)
        let current = nativeInstructionReceipt(intentID: commandID.uuidString)
        let outcome = Self.currentCompanionInstructionReceipt(receipt, observed: current)
        if outcome.phase == .waiting {
            deliverQueuedInputs(explicitTarget: outcome.target.sessionID)
        }
        return companionInstructionVerdict(.init(receipt: outcome), commandID)
    }

    private func companionDecisionVerdict(
        _ decision: OrchestrationDecision, _ commandID: UUID,
    ) -> CompanionCommandResult.Reason? {
        switch decision.deliveryState {
        case .accepted, .effective:
            return nil
        case .failed, .cancelled, .notRequested:
            explain(commandID, decision.outcome ?? String(localized: "Nicht zugestellt.", bundle: .main))
            return .failed
        default:
            explain(commandID, Self.deliveryUnclear)
            return .alreadyProcessed
        }
    }

    static func isQueuedCompanionInstruction(
        _ decision: OrchestrationDecision, receipt: NativeInstructionReceipt,
    ) -> Bool {
        decision.actionKind == .userReply && decision.inReplyTo == decision.actionID
            && [.preparingDelivery, .sending, .accepted, .effective].contains(decision.deliveryState)
            && receipt.receiptID == decision.actionID && receipt.intentID == decision.actionID.uuidString
            && receipt.authorizationID == receipt.intentID
            && receipt.authorizationScope == CockpitCompanionQueuedInstructions.authorizationScope
            && receipt.target.sessionID == decision.target.sessionID
            && receipt.target.projectID == decision.target.projectID
            && receipt.target.accountID == decision.target.accountID
            && receipt.target.threadID == decision.target.threadID
    }

    static func currentCompanionInstructionReceipt(
        _ original: NativeInstructionReceipt, observed: NativeInstructionReceipt?,
    ) -> NativeInstructionReceipt {
        guard let observed, observed.receiptID == original.receiptID, observed.intentID == original.intentID,
              observed.payloadDigest == original.payloadDigest, observed.target == original.target,
              observed.authorizationID == original.authorizationID,
              observed.authorizationScope == original.authorizationScope,
              observed.revision >= original.revision else { return original }
        return observed
    }

    private func companionInstructionVerdict(
        _ outcome: UserInstructionOutcome, _ commandID: UUID,
    ) -> CompanionCommandResult.Reason? {
        switch outcome {
        case .delivered:
            return nil
        case let .waitingForFreeInput(receipt):
            CockpitCompanionQueuedInstructions.watch(commandID, receipt: receipt)
            CockpitCompanion.shared.bridge.explainCommand(
                commandID, UserInstructionOutcome.waitingDetail, waitsForFreeInput: true,
            )
            return .alreadyProcessed
        case let .awaitingAcceptance(receipt):
            CockpitCompanionQueuedInstructions.watch(commandID, receipt: receipt)
            CockpitCompanion.shared.bridge.explainCommand(
                commandID, UserInstructionOutcome.acceptanceDetail, waitsForFreeInput: true,
            )
            return .alreadyProcessed
        case let .failed(detail):
            explain(commandID, detail)
            return .failed
        case let .deliveryUnclear(_, detail):
            explain(commandID, detail)
            return .alreadyProcessed
        }
    }
}
