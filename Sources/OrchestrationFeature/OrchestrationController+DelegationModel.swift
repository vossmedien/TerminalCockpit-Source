import CoreDomain
import Foundation

extension OrchestrationController {
    static func withDelegation(
        _ decision: OrchestrationDecision, finding: OrchestrationFinding,
    ) -> OrchestrationDecision {
        guard let delegation = finding.delegation else { return decision }
        var result = decision
        result.intendedModel = nil
        result.delegationModel = delegation.model.map { .init(model: $0, reasoningEffort: delegation.effort) }
        result.delegationReasoningEffort = delegation.effort
        // The controller binds the stable review identity immediately before claiming execution.
        if let work = delegation.independentWork ?? delegation.additionalIndependentWork {
            result.independentWork = .init(reviewKey: "unbound", work: work)
            result.actionKind = .delegation
        }
        return result
    }

    /// Validates requested child settings on the existing target account; never switches accounts.
    func validateDelegationModel(
        _ decision: OrchestrationDecision, snapshot: OrchestrationRuntimeSnapshot? = nil,
    ) async throws {
        guard decision.independentWork == nil else { throw OrchestrationError.invalidAssessment }
        guard decision.actionKind == .delegation else { return }
        let effort = decision.delegationReasoningEffort ?? decision.delegationModel?.reasoningEffort
        guard decision.delegationModel != nil || effort != nil else { return }
        guard let requested = decision.delegationModel?.model ?? snapshot?.configuredModel?.model
        else { throw OrchestrationError.modelUnavailable }
        let models = try await runtime.models(accountID: decision.target.accountID)
        guard requested.count <= 120,
              let model = models.first(where: { $0.model == requested && !$0.hidden }),
              effort.map({ effort in
                  effort.count <= 40 && model.reasoningOptions.contains { $0.effort == effort }
              }) ?? true else { throw OrchestrationError.modelUnavailable }
    }

    static func delegationInstruction(_ decision: OrchestrationDecision) -> String {
        guard decision.actionKind == .delegation else { return "" }
        let selection = decision.delegationModel
        return """
        Native Delegationsreferenz: \(decision.actionID.uuidString).
        Nur für ein zulässiges natives Kind: Modell \(selection?.model ?? "aus der Hauptsession erben"),
        Effort \(decision.delegationReasoningEffort ?? selection?
            .reasoningEffort ?? "geltende native Vererbung/Vorgaben beachten").
        Hauptsession, Account, bestehendes Goal, Modell und Effort bleiben erhalten. Falls der native
        Harness das Kind nicht erlaubt, benenne die Grenze; starte keinen Ersatzprozess oder Worker.
        Übernimm Referenz, Quellen, Abnahme, eigene Dateien und Stop-Bedingung in das eigenständige Briefing.
        Melde tatsächlichen Kind-Thread und beobachtetes Modell/Effort getrennt von der Empfehlung.
        """
    }
}
