import CompanionAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// Existing ledger admission precedes this path; failure after a switch attempt remains unknown.
    func changeModelFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard command.action == .changeSessionModel, let original = command.targetBinding,
              let change = command.modelChange, change.isValid,
              command.commandID == execution.permit.authentication.requestID,
              let session = execution.target, let reference = modelSwitchReference(for: session),
              let capability = companionModelControl(for: session, binding: original),
              capability.capabilityRevision == change.capabilityRevision, capability.choices.contains(change.choice)
        else { return .targetGone }
        let authorization: CockpitModelSwitchAuthorization
        do { authorization = try await companionModelAuthorization(session, command: command, execution: execution) }
        catch { return .notPermitted }
        let detail = "Originalauftrag angenommen; Modellkonfiguration wartet auf die erlaubte Anwendung."
        guard CockpitCompanionModelControl.begin(command, detail: detail) else { return .notPermitted }
        do {
            try await authorization.authorize()
            if session.model != change.choice.model || session.reasoning != change.choice.reasoning {
                try await applySessionModelSwitch(
                    session, reference: reference,
                    selection: .init(model: change.choice.model, reasoningEffort: change.choice.reasoning),
                    policy: .waitForCompletion, authorization: authorization,
                )
            }
            try await authorization.authorize()
            guard let current = workspaceSessions.first(where: { $0.id == session.id }),
                  current.model == change.choice.model, current.reasoning == change.choice.reasoning
            else { throw SessionInputNotWanted() }
        } catch {
            let detail = "Modellwirkung unbestätigt; Originalauftrag am Mac abgleichen, nicht erneut senden."
            recordCompanionModelResult(command, phase: "unknown", detail: detail)
            return .alreadyProcessed
        }
        let configured = "Am Originalthread konfiguriert; tatsächliches Turnmodell bleibt separat zu bestätigen."
        recordCompanionModelResult(command, phase: "configured", detail: configured)
        return nil
    }

    private func recordCompanionModelResult(_ command: CompanionCommand, phase: String, detail: String) {
        guard let binding = command.targetBinding else { return }
        CockpitCompanionModelControl.finish(command, phase: phase, detail: detail)
        var receipt = CompanionCommandReceipt(
            commandID: command.commandID, binding: binding, intentID: command.commandID.uuidString,
            phase: phase, updatedAt: Date(),
        )
        receipt.source = "CompanionCommandLedger; existing original model switch configuration"
        receipt.waitReason = detail
        receipt.nextAction = phase == "configured" ? "Tatsächliches Modell im nächsten nativen Turn prüfen." : detail
        CockpitCompanion.shared.bridge.recordReceipt(receipt, for: command)
        CockpitCompanion.shared.bridge.explainCommand(command.commandID, detail)
    }
}
