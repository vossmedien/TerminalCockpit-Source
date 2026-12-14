import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func typeIntoSession(_ action: OrchestratorAction, context: inout ActionContext) async throws -> String {
        let target = try requireSession(action.session, origin: context.origin)
        try CockpitScheduledOrchestratorExecution.requireProject(target.projectID, run: context.scheduledRun)
        try requireRouting(
            to: target, origin: context.origin, userDirected: context.userDirected, request: context.request,
            requestID: context.requestID,
        )
        switch action.kind {
        case .setGoal:
            return try await typeGoalIntoSession(action, target: target, context: &context)
        case .sendMessage:
            guard let text = action.text else { throw NativeControlError("Nachricht fehlt.") }
            let woke = try await wakeForOrchestratorMessage(target)
            let scheduled = context.scheduledRun
            let receipt = await enqueueNativeInstruction(
                intentID: scheduled
                    .map { ScheduledOrchestratorInstruction.intentID(for: $0, index: context.actionIndex) }
                    ?? Self.orchestratorMessageIntent(requestID: context.requestID, index: context.actionIndex),
                payloadIdentity: "orchestrator-message/v1",
                text: SessionInputSender.orchestrator.typed(text, claude: target.isClaudeSession),
                into: target, authorizationID: scheduled?.id,
                authorizationScope: ScheduledOrchestratorInstruction.authorizationScope, sender: .orchestrator,
            )
            context.nativeInstructions.append(receipt)
            let status = try Self.orchestratorMessageStatus(
                receipt,
                label: SessionDisplayName.label(for: target, among: workspaceSessions),
            )
            return woke ? "Session schlief und wurde geweckt. " + status : status
        default:
            throw NativeControlError("Keine Eingabeaktion.")
        }
    }

    /// Wake first, deliver after: a sleeping target has no runtime the journal could bind to.
    private func wakeForOrchestratorMessage(_ target: WorkspaceSession) async throws -> Bool {
        guard runtimeStore.runtime(for: target.id)?.lifecycle.isRunning != true,
              CockpitResourceComposition.shared.wakesForInput(target.id) else { return false }
        guard await wakeSleepingSessionNow(target.id) else {
            throw NativeControlError(
                "Session schläft; Wecken gerade nicht möglich (läuft schon, gesperrt oder gestoppt). "
                    + "Nichts gesendet; später erneut senden.",
            )
        }
        return true
    }

    private func typeGoalIntoSession(
        _ action: OrchestratorAction, target: WorkspaceSession, context: inout ActionContext,
    ) async throws -> String {
        guard let goal = action.goal else { throw NativeControlError("Goal fehlt.") }
        guard !NativeInstructionJournal.shared.records.values.contains(where: {
            $0.receipt.target.sessionID == target.id && $0.receipt.launchPlan?.requestedGoalDigest != nil
                && [.waiting, .sending, .submitted, .unknown, .accepted].contains($0.receipt.phase)
        })
        else {
            throw NativeControlError("Das neue Worker-Goal gehört zum Initialbrief; keine zweite Initialisierung.")
        }
        if context.scheduledRun != nil {
            let receipt = try await enqueueScheduledGoalRequest(goal, into: target, context: context)
            context.nativeInstructions.append(receipt)
            return try scheduledGoalRequestStatus(receipt, session: target)
        }
        let label = SessionDisplayName.label(for: target, among: workspaceSessions)
        Task { await deliverSessionInput(goal, kind: .goal, to: target) }
        return String(localized: "Ziel für \(label): wird eingegeben, sobald die Eingabe frei ist.", bundle: .main)
    }

    /// The original user request and action slot survive a re-evaluation; equal text is no dedupe key.
    static func orchestratorMessageIntent(requestID: UUID?, index: Int) -> String {
        requestID.map { "orchestrator-message/v1|\($0.uuidString)|\(index)" } ?? UUID().uuidString
    }

    static func orchestratorMessageStatus(_ receipt: NativeInstructionReceipt, label: String) throws -> String {
        let reference = receipt.receiptID.uuidString
        switch UserInstructionOutcome(receipt: receipt) {
        case .waitingForFreeInput:
            return "Nachricht für \(label) dauerhaft vorgemerkt; wartet auf freie Eingabe. Beleg: \(reference)."
        case .awaitingAcceptance:
            return "Nachricht für \(label) wird zugestellt; native Annahme offen. Beleg: \(reference)."
        case .delivered:
            return "Nachricht für \(label) nativ angenommen. Beleg: \(reference)."
        case let .deliveryUnclear(_, detail):
            throw NativeControlError("\(detail) Originalbeleg \(reference) abgleichen; nicht erneut senden.")
        case let .failed(detail):
            throw NativeControlError("\(detail) Beleg: \(reference).")
        }
    }
}
