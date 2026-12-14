import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import os
import PersistenceAPI
import ProjectFeature
import ReleaseChannelFeature

/// A selected launch model is a request, not a native observation of the worker's active model.
struct ExternalJevChoice {
    var recommendation: ExternalDelegationReceipt.JevRecommendation
    var model: OrchestrationModelSelection?
    var effectReason: DecisionEffect.Reason?
}

/// Jev's model need for an external delegation, asked once before its worker starts. There is no
/// coordinator plan to carry the hint, so the receipt records it. Only a live sessionState site
/// applies it, and then only a mechanical or routine need without a model or effort the requester
/// named: the worker requests its provider's routine model; provider and account stay. Without an
/// answer within the deadline the worker starts as before. Project-lead delegations use Jev's class
/// through `WorkerTaskClassRouting` instead (ADR 0040).
extension CockpitRootView {
    static let externalJevDeadline: Duration = .seconds(3)
    /// Task-class routing is low-risk compared to live session-state interventions, so it caps
    /// Jev's confidence requirement at 0.65 instead of inheriting the strict 0.80 sessionState gate.
    static let delegationClassThreshold: Double = 0.65

    func recommendExternalModel(
        _ action: inout OrchestratorAction, request: DelegationRequest, project: PersistedProject,
    ) async -> ExternalJevChoice {
        let jev = CockpitJev.shared
        let mode = jev.mode(.sessionState, project: project.name)
        guard mode != .off else {
            return .init(recommendation: .init(state: .unavailable, reason: String(
                localized: "Jev ist für dieses Projekt aus.", bundle: .main,
            )))
        }
        if let choice = externalModelPreflight(action, request: request, project: project) {
            return choice
        }
        let consult = DecisionRequest(
            sites: [.sessionState], project: project.name, sessionID: nil,
            state: DecisionState(
                goal: request.goal ?? request.task, screenTail: request.task, lastMessage: request.reason ?? "",
                contract: request.contract.map { WorkerBrief.contractSection($0, task: request.task) },
            ),
            baselines: [.sessionState: DecisionCatalog.SessionState.orchestratorCanAnswer.rawValue],
        )
        let record = await Self.firstResult(within: Self.externalJevDeadline) {
            await jev.consult(consult)[.sessionState]
        }
        let outcome = Self.externalRecommendation(
            record: record, mode: mode,
            threshold: min(jev.settings.threshold(for: .sessionState), Self.delegationClassThreshold),
            action: action,
            requested: request.model != nil, routineModel: Self.workerRoutineModel(
                orchestration?.state.settings, catalog: orchestration?.coordinatorModelIDs ?? [],
            ),
        )
        if let model = outcome.model {
            action.model = model.model
            action.reasoning = model.reasoningEffort ?? action.reasoning
        }
        return outcome
    }

    private func externalModelPreflight(
        _ action: OrchestratorAction, request: DelegationRequest, project: PersistedProject,
    ) -> ExternalJevChoice? {
        do {
            _ = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: nil, project: project.id)
            _ = try workerExecutionAccount(
                action, provider: WorkerProvider.requested(action.provider), parent: nil, explicit: nil,
            )
        } catch {
            return .init(recommendation: .init(state: .unavailable, reason: String(
                localized: "Der Auftrag ist derzeit nicht freigegeben; keine Jev-Abfrage.", bundle: .main,
            )))
        }
        return Self.externalModelChoiceWithoutJudge(
            action: action, requested: request.model != nil,
        )
    }

    /// Only the requester's own model makes Jev's verdict moot; an effort alone is no model choice, as for
    /// leads. The orchestrator's assessor fills the action's model too, which is no requester choice
    /// (26.10.2026: every provider-less external delegation was logged as one and Jev was never asked);
    /// `requested` nil reads the action.
    static func externalModelChoiceWithoutJudge(
        action: OrchestratorAction, requested: Bool? = nil,
    ) -> ExternalJevChoice? {
        guard requested ?? (action.model != nil || action.reasoning != nil) else { return nil }
        return .init(recommendation: .init(state: .observing, reason: String(
            localized: "Der Auftrag nennt Modell oder Effort; diese Angabe hat Vorrang.", bundle: .main,
        )), effectReason: .requesterChoice)
    }

    /// The verdict and selected launch configuration; native application stays separate.
    static func externalRecommendation(
        record: DecisionRecord?, mode: DecisionMode, threshold: Double, action: OrchestratorAction,
        requested: Bool? = nil, routineModel: OrchestrationModelSelection?,
    ) -> ExternalJevChoice {
        guard let record else {
            return .init(recommendation: .init(state: .unavailable, reason: String(
                localized: "Keine Jev-Antwort: Fehler oder länger als 3 s.", bundle: .main,
            )))
        }
        guard let hint = DecisionDelegationRecommendation(classOf: record, minimumConfidence: threshold) else {
            return .init(recommendation: .init(state: .unavailable, decisionID: record.id.uuidString, reason: String(
                localized: "Jev-Empfehlung unvollständig oder unter der Schwelle.", bundle: .main,
            )), effectReason: .belowThreshold)
        }
        let routine = routineWorkerModel(provider: action.provider, routineModel: routineModel)
        let observing: (text: String, reason: DecisionEffect.Reason)? = if mode != .live {
            (String(localized: "Jev beobachtet hier nur (nicht live).", bundle: .main), .shadowMode)
        } else if ![.mechanical, .routine].contains(hint.modelRequirement) {
            (String(localized: "Kein Routinebedarf; Standardmodell bleibt.", bundle: .main), .notApplicable)
        } else if requested ?? (action.model != nil || action.reasoning != nil) {
            (String(
                localized: "Der Auftrag nennt Modell oder Effort; diese Angabe hat Vorrang.", bundle: .main,
            ), .requesterChoice)
        } else if routine == nil {
            (
                String(localized: "Für diesen Anbieter ist kein Routinemodell bekannt.", bundle: .main),
                .notApplicable,
            )
        } else {
            nil
        }
        let recommendation = ExternalDelegationReceipt.JevRecommendation(
            state: .observing, decisionID: hint.decisionID.uuidString,
            modelRequirement: hint.modelRequirement.rawValue, contextDependency: hint.contextDependency.rawValue,
            reason: observing?.text ?? String(
                localized: "Routine-Modell ausgewählt; native Modellbestätigung steht noch aus.", bundle: .main,
            ),
        )
        return .init(
            recommendation: recommendation, model: observing == nil ? routine : nil,
            effectReason: observing?.reason ?? .confidencePassed,
        )
    }

    /// A successful launch confirms the start, not which model the native runtime actually uses.
    func recordExternalJevEffect(_ choice: ExternalJevChoice, started: Bool) {
        // Only verdicts still in `recent` can carry the effect; an evicted one stays without it.
        guard let effect = Self.externalJevEffect(choice, started: started),
              let record = CockpitJev.shared.recent.first(where: { $0.id == effect.operationID }) else { return }
        CockpitJev.shared.recordEffect(record, effect: effect)
    }

    /// The worker's reported result labels the verdict, apart from session state comparisons.
    func settleExternalJev(_ receipt: ExternalDelegationReceipt) {
        guard let id = receipt.jevRecommendation?.decisionID.flatMap(UUID.init(uuidString:)),
              let outcome = receipt.report?.outcome,
              let record = CockpitJev.shared.recent.first(where: { $0.id == id }) else { return }
        CockpitJev.shared.settle(record, outcome: outcome, source: .externalDelegationReport)
    }

    static func externalJevEffect(_ choice: ExternalJevChoice, started: Bool) -> DecisionEffect? {
        guard let id = choice.recommendation.decisionID.flatMap(UUID.init(uuidString:)),
              let reason = choice.effectReason else { return nil }
        let (status, why): (DecisionEffect.Status, DecisionEffect.Reason) = if !started {
            (.unknown, .missingEvidence)
        } else if choice.model != nil {
            // The current launch path has no native model/effort confirmation receipt.
            (.unknown, .missingEvidence)
        } else {
            // The rule path explains the selection; it likewise does not observe the native model.
            (.unknown, reason)
        }
        return DecisionEffect(operationID: id, kind: .externalWorkerModel, status: status, reason: why)
    }

    /// The routine model of the worker's own provider, from the settings only; no model name is
    /// guessed for any provider. xAI shares the Codex path but never a Codex routine model.
    static func routineWorkerModel(
        provider: String?, routineModel: OrchestrationModelSelection?,
    ) -> OrchestrationModelSelection? {
        guard provider?.lowercased() != RuntimeProviderID.xAI.rawValue else { return nil }
        let own: OrchestrationCoordinatorProvider? = switch WorkerProvider(provider) {
        case .claude: .claudeCode
        case .codex: .codex
        case .deepseek, .opencode, .antigravity, nil: nil
        }
        guard let routineModel, let own, routineModel.effectiveProvider == own else { return nil }
        return routineModel
    }

    /// The user's routine model, else the cheaper one the settings derive for routine coordinator
    /// turns; the configured model itself is not a routine choice.
    static func workerRoutineModel(
        _ settings: OrchestrationSettings?, catalog: [String] = [],
    ) -> OrchestrationModelSelection? {
        guard let settings else { return nil }
        if let routine = settings.routineModel {
            return routine
        }
        let derived = settings.coordinatorModel(escalated: false, catalog: catalog)
        return derived == settings.modelStrategy.selection ? nil : derived
    }

    /// The work's result, or nil once the limit passes first; the work itself may finish later.
    static func firstResult<T: Sendable>(
        within limit: Duration, _ work: @escaping @Sendable () async -> T?,
    ) async -> T? {
        await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (T?) -> Void = { value in
                guard resumed.withLock({ done in
                    defer { done = true }
                    return !done
                }) else { return }
                continuation.resume(returning: value)
            }
            Task { await finish(work()) }
            Task {
                try? await Task.sleep(for: limit)
                finish(nil)
            }
        }
    }
}
