import CoreDomain
import Foundation

/// A one-shot assessment used only when the configured coordinator cannot spend a control turn.
/// It deliberately has no coordinator history: changing the account, provider or native thread of
/// an existing coordinator in order to route a new worker would violate the original session's
/// binding. The resulting action is still checked against the caller's fresh candidate list.
public struct AutomaticSessionStartAssessment: Sendable {
    public let assessment: OrchestrationAssessment
    public let accountID: AccountID
    public let selection: OrchestrationModelSelection

    public init(assessment: OrchestrationAssessment, accountID: AccountID, selection: OrchestrationModelSelection) {
        self.assessment = assessment
        self.accountID = accountID
        self.selection = selection
    }
}

public extension OrchestrationController {
    /// Uses an independently admitted Codex or Claude candidate only after the existing
    /// coordinator's control quota has rejected the request. Returning `nil` preserves the normal
    /// coordinator conversation and its receipts. DeepSeek can be selected for the worker, but is
    /// not a safe assessor because it has no structured coordinator evaluator.
    func assessAutomaticSessionStart(
        _ prompt: String,
        candidates: [NewSessionTaskRequest.Candidate],
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> AutomaticSessionStartAssessment? {
        guard state.settings.enabled, let coordinatorAccount = state.settings.orchestratorAccountID,
              !usesClaudeCoordinator
        else { return nil }
        let coordinatorHasQuota = await coordinatorQuotaAllows(coordinatorAccount)
        guard !coordinatorHasQuota else { return nil }
        return try await assessCandidateBoundSessionStart(prompt, candidates: candidates, authorize: authorize)
    }

    /// Assesses a new, independent worker request through one admitted account without changing
    /// the configured coordinator. External delegations use this because they have no parent chat
    /// whose coordinator turn could make the provider decision.
    func assessCandidateBoundSessionStart(
        _ prompt: String,
        candidates: [NewSessionTaskRequest.Candidate],
        busyWait: Duration = .seconds(600), turnLimit: Duration? = nil,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> AutomaticSessionStartAssessment {
        guard state.settings.enabled, await waitForEvaluationToFinish(timeout: busyWait),
              state.settings.enabled else {
            throw OrchestrationError.unavailable
        }
        // The shared native evaluator admits one assessment; use the existing completion gate
        // so concurrent task/delegation intake waits instead of failing as unavailable.
        isEvaluating = true
        defer { isEvaluating = false }
        guard let selected = Self.automaticSessionAssessmentCandidate(
            candidates, routine: state.settings.routineModel,
        ) else { throw OrchestrationError.quotaRestricted }

        try await requireRequestAuthorization(authorize)
        guard workAllowed(), !Task.isCancelled, state.settings.enabled else { throw CancellationError() }
        let fullPrompt = await coordinatorPrompt(prompt) + OrchestratorActions.oneShotStartFormat
        let assessment = try await withinTurnLimit(turnLimit) {
            try await self.runtime.evaluate(
                accountID: selected.accountID, threadID: nil, prompt: fullPrompt, model: selected.selection,
                authorize: authorize,
            )
        }
        try await requireRequestAuthorization(authorize)
        guard workAllowed(), !Task.isCancelled, state.settings.enabled else { throw CancellationError() }
        return .init(assessment: assessment, accountID: selected.accountID, selection: selected.selection)
    }

    internal static func automaticSessionAssessmentCandidate(
        _ candidates: [NewSessionTaskRequest.Candidate], routine: OrchestrationModelSelection?,
    ) -> (accountID: AccountID, selection: OrchestrationModelSelection)? {
        let assessable = candidates.filter { ["codex", "claude"].contains($0.provider) }
        // A Claude subscription is an independent route when the fixed Codex controller is out of
        // quota. Otherwise preserve the already configured provider where it is still offered.
        let preferredProvider = routine?.effectiveProvider == .claudeCode ? "claude" : "codex"
        let candidate = assessable.first(where: { $0.provider == preferredProvider })
            ?? assessable.first(where: { $0.provider == "claude" })
            ?? assessable.first
        guard let candidate else { return nil }
        let provider: OrchestrationCoordinatorProvider = candidate.provider == "claude" ? .claudeCode : .codex
        let matchingRoutine: (model: NewSessionTaskRequest.Candidate.Model, effort: String?)? = routine
            .flatMap { routine in
                guard routine.effectiveProvider == provider else { return nil }
                return candidate.models.first { $0.id.caseInsensitiveCompare(routine.model) == .orderedSame }
                    .map { (model: $0, effort: routine.reasoningEffort) }
            }
        let model = matchingRoutine?.model ?? candidate.models.first
        guard let model else { return nil }
        let routineEffort = matchingRoutine?.effort
        let effort = routineEffort.flatMap { wanted in
            model.efforts.first { $0.caseInsensitiveCompare(wanted) == .orderedSame }
        } ?? model.efforts.first
        guard let effort else { return nil }
        return (
            candidate.accountID,
            .init(model: model.id, reasoningEffort: effort, provider: provider),
        )
    }
}
