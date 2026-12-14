import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitRootView {
    func submitAutomaticNewSessionTask(
        _ request: NewSessionTaskRequest, controller: OrchestrationController, assessmentID: UUID,
        authorize: @escaping @Sendable () async throws -> Void, execution: CockpitCompanionExecution?,
    ) async throws -> String? {
        guard request.isAutomatic, let alternative = try await controller.assessAutomaticSessionStart(
            request.prompt, candidates: request.candidates, authorize: authorize,
        ) else { return nil }
        let extracted = OrchestratorActions.proposedSessionStart(from: alternative.assessment.reply ?? "")
        let result = await executeNewSessionTask(
            request, assessmentID: assessmentID, actions: extracted.actions, authorize: authorize, execution: execution,
        )
        guard !result.failed else {
            throw await newSessionTaskFailure(
                request, result: result, response: alternative.assessment.reply, notice: controller.notice,
            )
        }
        let reason = extracted.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let assessor = alternative.selection.effectiveProvider == .claudeCode ? "Claude" : "Codex"
        let route = "Bewertung: \(assessor) · \(alternative.selection.model)"
            + " · \(alternative.selection.reasoningEffort ?? "Standard")"
        return result.text + "\n" + route + (reason.isEmpty ? "" : "\nAuswahlgrund (Orchestrator): " + reason)
    }

    func submitCoordinatedNewSessionTask(
        _ request: NewSessionTaskRequest, controller: OrchestrationController, assessmentID: UUID,
        authorize: @escaping @Sendable () async throws -> Void, execution: CockpitCompanionExecution?,
    ) async throws -> String {
        var result: OrchestratorActionReceipt?
        let response = await controller.sendChat(
            request.prompt, inReplyTo: assessmentID, requestID: assessmentID, actions: .startSession,
            authorize: authorize, executeActions: { actions in
                let receipt = await executeNewSessionTask(
                    request, assessmentID: assessmentID, actions: actions, authorize: authorize, execution: execution,
                )
                result = receipt
                return receipt
            },
        )
        guard response != nil, let result, !result.failed else {
            throw await newSessionTaskFailure(
                request, result: result, response: response?.text, notice: controller.notice,
            )
        }
        guard request.isAutomatic, let reason = response?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !reason.isEmpty else { return result.text }
        return result.text + "\nAuswahlgrund (Orchestrator): " + reason
    }

    func executeNewSessionTask(
        _ request: NewSessionTaskRequest, assessmentID: UUID, actions: [OrchestratorAction],
        authorize: @escaping @Sendable () async throws -> Void, execution: CockpitCompanionExecution?,
    ) async -> OrchestratorActionReceipt {
        do {
            var action = try request.boundAction(actions)
            guard let handoffID = action.handoffID, let model = action.model, let reasoning = action.reasoning
            else { throw NewSessionTaskRequest.Failure.missingSelection }
            let plan = await newSessionPlanChoice(
                request.planStart, task: request.task, project: request.projectName,
                intentID: "worker-handoff:" + handoffID,
            )
            // Nil without a plan keeps the contract digest of launches planned before plan starts existed.
            action.planFirst = plan.approval == nil ? nil : true
            action.planIsRoutine = plan.approval == .routine
            if action.agentMode == nil, plan.approval != nil {
                action.agentMode = NativeAgentMode.plan.rawValue
            }
            if request.isAutomatic {
                try await request.requireStillOffered(
                    action, in: newSessionTaskCandidates(
                        projectID: request.projectID, provider: request.provider, accountID: request.accountID,
                    ).candidates,
                )
            }
            var context = ActionContext(
                origin: nil,
                userDirected: true,
                request: request.prompt,
                requestID: assessmentID,
            )
            context.boundNewSessionProjectID = request.projectID
            context.authorizeEffect = authorize
            let tile = try await startWorker(action, origin: nil, routing: context, execution: execution)
            let native = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + handoffID)
            return OrchestratorActionReceipt(
                text: "Neue Session: \(tile.rawValue.uuidString) · \(action.provider ?? "") · \(model) · \(reasoning)\n"
                    + plan.reason + "\n"
                    + (native.map { Self.workerHandoffStatus($0.receipt) } ?? "Native Annahme noch offen."),
                nativeInstructions: native.map { [$0.receipt] } ?? [],
            )
        } catch { return OrchestratorActionReceipt(text: error.localizedDescription, failed: true) }
    }
}
