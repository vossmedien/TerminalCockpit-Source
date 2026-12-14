import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import SessionFeature

/// External and orchestrator delegations route by task class like a lead's (user decision 26.10.2026):
/// without the requester's own model, Jev's live class decides, else the request's `task_class`;
/// routine and demanding work is spread by quota over providers and accounts first (TC#115,
/// `quotaSpreadRoute`); mechanical and routine work goes to OpenCode (Go before free, TC#73,
/// `openCodeClassRoute`), then
/// mechanical work goes through the register, routine and demanding work through the register within
/// Claude (a top model while its own week lasts, else Opus; user decision 9.11.2026), then the fixed table
/// on Claude Opus (medium/high), or Codex when no Claude account admits the class (`codexClassFallback`),
/// unless the requester named a provider or account. Every choice is checked
/// like a lead's before it replaces the assessor's; a failing one keeps the assessor's proposal.
/// Ceiling: on the fixed table a Claude model whose own weekly limit is spent is not filtered, the start
/// admission checks the account's general quota only; the register reads each model's own week.
extension CockpitRootView {
    struct ExternalClassRoute: Equatable {
        let taskClass: DelegationTaskClass
        let source: WorkerTaskClassRouting.Source
        let note: String
    }

    struct ExternalClassPlan: Equatable {
        let taskClass: DelegationTaskClass
        let source: WorkerTaskClassRouting.Source
        /// Routine or demanding work without a named account or another provider moves to Claude's register.
        let toClaude: Bool
        /// Only a request that left the provider open (`nil` or `auto`) and named no account may fall back from
        /// Claude to Codex; an explicit `provider: "claude"` never does (TC#314, TC#306).
        let allowsCodexFallback: Bool
    }

    /// The class that routes an external delegation. An effort alone is no model choice, as for leads.
    static func externalClassPlan(
        request: DelegationRequest, jevClass: DelegationTaskClass?,
    ) -> ExternalClassPlan? {
        guard request.model == nil, let taskClass = jevClass ?? request.taskClass else { return nil }
        let explicitProvider = WorkerTaskClassRouting.isExplicitProvider(request.provider)
        let normalized = request.provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let onClaude = !explicitProvider || normalized == WorkerProvider.claude.rawValue
        return .init(
            taskClass: taskClass, source: jevClass == nil ? .lead : .jev,
            toClaude: taskClass != .mechanical && request.account == nil && onClaude,
            allowsCodexFallback: taskClass != .mechanical && request.account == nil && !explicitProvider,
        )
    }

    func routeExternalByClass(
        _ action: inout OrchestratorAction, request: DelegationRequest, project: PersistedProject,
        jev: ExternalDelegationReceipt.JevRecommendation,
    ) async -> ExternalClassRoute? {
        let bound = try? applyProjectAccountBinding(request, projectID: project.id)
        let effectiveRequest = bound?.request ?? request
        let bindingNote = bound?.note
        let live = CockpitJev.shared.mode(.sessionState, project: project.name) == .live
        guard let plan = Self.externalClassPlan(
            request: effectiveRequest, jevClass: live ? Self.externalJevClass(jev) : nil,
        )
        else { return nil }
        var classed = effectiveRequest
        (classed.taskClass, classed.reasoning) = (plan.taskClass, nil)
        // The class sets the admission minimum, also for the assessor's proposal when no route applies.
        action.taskClass = plan.taskClass
        readmitForClass(&action, request: effectiveRequest, taskClass: plan.taskClass)
        let dropped = Self.joinedNote(
            bindingNote, request.reasoning.map { "Denkstufe \($0) ohne Modell ist keine Modellwahl." },
        ).map { $0 + " " } ?? ""
        // Routine and demanding work by quota over providers and accounts first (TC#115); then OpenCode (Go
        // before free) for its enabled classes (TC#73); then mechanical work over every provider, routine
        // and demanding work within Claude (`registerProvider`). Each route declines a provider it does not serve.
        let routes = [
            { quotaSpreadRoute(classed, project: project, jev: nil) },
            { openCodeClassRoute(classed, project: project, jev: nil) },
            { registryWorkerRoute(classed, project: project, jev: nil) },
        ]
        for (index, next) in routes.enumerated()
            where (index == 0 || plan.taskClass == .mechanical || plan.toClaude) && effectiveRequest.account == nil {
            guard let route = next(),
                  let routed = await externalRegistryAction(action, route: route, request: classed, project: project)
            else { continue }
            action = routed
            return .init(taskClass: plan.taskClass, source: plan.source, note: dropped + (route.routing.note ?? ""))
        }
        guard let routed = await externalTableAction(action, plan: plan, request: classed, project: project)
        else { return nil }
        action = routed.action
        return .init(taskClass: plan.taskClass, source: plan.source, note: dropped + routed.note)
    }

    /// The register's choice with the checks of `registryWorkerAction`, or nil to keep the assessor's.
    private func externalRegistryAction(
        _ action: OrchestratorAction, route: RegistryWorkerRoute, request: DelegationRequest, project: PersistedProject,
    ) async -> OrchestratorAction? {
        do {
            var routed = action
            (routed.provider, routed.account) = (route.provider.rawValue, route.account.rawValue.uuidString)
            let account = try workerExecutionAccount(routed, provider: route.provider, parent: nil, explicit: nil)
            // OpenCode's account choice skips the admission; the start would refuse.
            try requireAutomaticAccountWork(account)
            var selection = route.selection
            if route.provider == .opencode {
                selection = try openCodeWorkerSelection(
                    model: selection.model, taskClass: route.routing.taskClass, planFirst: request.planFirst,
                    project: project, account: account,
                )
            } else {
                await modelCatalogController.load(accountID: account)
                selection = try WorkerModelCompatibility.delegationSelection(
                    model: selection.model, reasoning: selection.reasoningEffort,
                    catalog: modelCatalogController.state(for: account),
                )
            }
            try WorkerModelCompatibility.require(provider: route.provider, model: selection.model)
            Self.applyExternalSelection(
                &routed,
                request: request,
                selection: selection,
                taskClass: route.routing.taskClass,
            )
            return routed
        } catch {
            let reason = error.localizedDescription
            CockpitOrchestrationLog.logger.notice(
                "model registry choice for \(request.id, privacy: .public) not usable: \(reason, privacy: .public)",
            )
            CockpitModelRegistry.shared.noteStartFailure(reason)
            CockpitWorkerPlans.chosen[request.id] = nil
            return nil
        }
    }

    /// The fixed table for the class on the assessor's provider, or on Claude for routine and demanding
    /// work without a named provider (on Codex when no Claude account admits the class); nil when no
    /// account or catalog confirms it.
    private func externalTableAction(
        _ action: OrchestratorAction, plan: ExternalClassPlan, request: DelegationRequest, project: PersistedProject,
    ) async -> (action: OrchestratorAction, note: String)? {
        var routed = action
        let codex = plan.allowsCodexFallback ? codexClassFallback(
            plan.taskClass, parent: routed.link.flatMap { resolveSession($0, origin: nil) }, projectID: project.id,
        ) : nil
        if let codex {
            (routed.provider, routed.account) = (WorkerProvider.codex.rawValue, codex.account.rawValue.uuidString)
            (routed.model, routed.reasoning) = (codex.selection.model, codex.selection.reasoningEffort)
        } else if plan.toClaude, WorkerProvider(routed.provider) != .claude {
            (routed.provider, routed.account) = (WorkerProvider.claude.rawValue, nil)
            (routed.model, routed.reasoning) = (nil, nil)
        }
        // An external order has no queue to wait in: the table applies, on the account the unpaced choice
        // takes (review TC#115).
        guard let provider = WorkerProvider(routed.provider),
              let account = try? workerExecutionAccount(
                  routed, provider: provider, parent: nil, explicit: nil,
              )
        else { return nil }
        CockpitWorkerPlans.note(request.id, account: account)
        await modelCatalogController.load(accountID: account)
        var fallback = routed.model ?? ""
        if routed.model == nil {
            fallback = await workerModel(for: account, project: project, provider: provider).model
        }
        let outcome = WorkerTaskClassRouting.resolve(
            explicit: false, jev: nil, lead: plan.taskClass, provider: provider, fallbackModel: fallback,
            catalog: modelCatalogController.state(for: account),
        )
        guard let selection = outcome.selection,
              (try? WorkerModelCompatibility.require(provider: provider, model: selection.model)) != nil
        else { return nil }
        routed.account = account.rawValue.uuidString
        Self.applyExternalSelection(&routed, request: request, selection: selection, taskClass: plan.taskClass)
        let note = Self.joinedNote(codex?.note, outcome.note)
            ?? "Aufgabenklasse \(plan.taskClass.rawValue): \(selection.model)/\(selection.reasoningEffort)."
        return (routed, note)
    }

    /// Only an account the requester named keeps the general minimum. The assessor's or a binding's choice is
    /// admitted again for the applied class, else the automatic choice takes over, so a demanding worker never
    /// starts below the class minimum on an account picked before Jev's class was known.
    private func readmitForClass(
        _ routed: inout OrchestratorAction, request: DelegationRequest, taskClass: DelegationTaskClass,
    ) {
        guard let chosen = routed.account, chosen != request.account, let provider = WorkerProvider(routed.provider),
              let account = try? workerAccountReference(chosen, provider: provider),
              automaticAccountWorkRefusal(account, minimum: classAdmissionMinimum(taskClass)) != nil
        else { return }
        // Model and effort came from the discarded account's catalog (the class plan exists only without the
        // requester's model); the next account resolves its own, also when no route applies afterwards.
        (routed.account, routed.model, routed.reasoning) = (nil, nil, nil)
    }

    /// Session delegations the coordinator plans because the project has no lead route by class the same
    /// way; Jev is asked as for a lead's delegation and the receipt records class, source and model.
    func routeSessionDelegationByClass(
        _ action: inout OrchestratorAction, request: DelegationRequest, requester: WorkspaceSession,
    ) async {
        guard let project = projectController.listedProjects.first(where: { $0.id == requester.projectID })
        else { return }
        let advice = await leadJevClass(request, project: project)
        guard let route = await routeExternalByClass(
            &action, request: request, project: project, jev: advice.recommendation,
        ), let model = action.model else { return }
        let selection = SessionModelSelection(model: model, reasoningEffort: action.reasoning ?? "medium")
        await noteLeadRouting(
            request.id, provider: WorkerProvider(action.provider), selection: selection, routing: .init(
                taskClass: route.taskClass, source: route.source, selection: selection, note: route.note,
            ), jev: advice,
        )
    }

    /// Model, effort and class only: an external worker has no lead that would escalate a failed class, so
    /// the lead brief's class section stays out, and the goal is fixed before the task can change.
    static func applyExternalSelection(
        _ action: inout OrchestratorAction, request: DelegationRequest, selection: SessionModelSelection,
        taskClass: DelegationTaskClass?,
    ) {
        action.goal = action.goal ?? request.goal ?? request.task
        (action.model, action.reasoning) = (selection.model, selection.reasoningEffort)
        action.taskClass = taskClass ?? action.taskClass
    }

    /// Jev's class from the receipt hint, which carries a need only above the site's threshold.
    static func externalJevClass(_ jev: ExternalDelegationReceipt.JevRecommendation) -> DelegationTaskClass? {
        guard jev.decisionID != nil, let need = jev.modelRequirement else { return nil }
        return DecisionDelegationRecommendation.ModelRequirement(rawValue: need)?.taskClass
    }
}

extension CockpitRootView {
    /// The receipt names the class that routed the worker. When Jev's class decided, its verdict took
    /// effect through the class route, so the earlier routine-model reason no longer applies.
    static func noteExternalClassRoute(_ route: ExternalClassRoute, on choice: inout ExternalJevChoice) {
        choice.recommendation.taskClass = route.taskClass.rawValue
        choice.recommendation.taskClassSource = route.source.rawValue
        guard route.source == .jev else {
            choice.recommendation.reason = [choice.recommendation.reason, route.note].compactMap(\.self)
                .joined(separator: " ")
            return
        }
        choice.recommendation.reason = route.note
        choice.model = nil
        choice.effectReason = .confidencePassed
    }
}
