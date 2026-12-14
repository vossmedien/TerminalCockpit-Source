import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import SessionFeature

/// A lead worker's provider, account and model from the dynamic register (D1b).
struct RegistryWorkerRoute: Equatable {
    let provider: WorkerProvider
    let account: AccountID
    let selection: SessionModelSelection
    var routing: WorkerTaskClassRouting.Outcome
    /// Chosen by quota over providers and accounts (`quotaSpreadRoute`): no account binding holds it.
    var spread = false
}

/// D1's precedence stays: a justified model ends routing and never reaches the register,
/// Jev's class wins over the lead's. A named account keeps the exact D1 path; a named provider
/// limits the register to it. Routine and demanding work is spread by quota over providers and accounts
/// first (`quotaSpreadRoute`, 16.11.2026); only without a candidate there it goes through the register
/// within Claude (`registerProvider`). Without a class, or when the register has no candidate or its
/// choice fails the account's catalog, the fixed D1 table decides as before (and the Codex fallback with it).
extension CockpitRootView {
    func registryWorkerRoute(
        _ request: DelegationRequest, project: PersistedProject, jev: LeadJevClass?,
    ) -> RegistryWorkerRoute? {
        guard request.account == nil, let filter = Self.registryProviderFilter(request.provider) else { return nil }
        let (taskClass, source) = WorkerTaskClassRouting.effectiveClass(
            explicit: false, jev: jev?.applied, lead: request.taskClass,
        )
        guard let taskClass, let named = WorkerTaskClassRouting.registerProvider(taskClass, named: filter) else {
            return nil
        }
        let registry = CockpitModelRegistry.shared
        var policy = CockpitModelRegistry.basePolicy
        policy.isCustomerProject = CockpitCustomerProjects.isCustomer(project, settings: orchestration?.state.settings)
        policy.provider = named
        let parent = orchestration?.projectLead(for: project.id).flatMap(projectLeadSession)
        let binding = automaticWorkerAccount(provider: named, projectID: project.id, parent: parent)
        let minimum = classAdmissionMinimum(taskClass)
        let candidates = registerCandidates(planning: request.id)
        let decision = WorkerModelSelector.choose(
            taskClass, models: registry.registry.models, accounts: candidates.filter {
                // TC#73: DeepSeek bills by API and runs only when the request names it.
                AutomaticWorkerProviders.admits($0.provider, named: named)
                    && CockpitAutomaticAccountSelection.registerPermits($0.id, boundTo: binding)
                    && automaticAccountWorkRefusal($0.id, minimum: minimum) == nil
            },
            learning: registry.learning, policy: policy,
            now: Date(),
        )
        registry.record(decision, delegation: request.id)
        guard let choice = decision.choice, let provider = WorkerProvider(rawValue: choice.model.provider) else {
            return nil
        }
        CockpitWorkerPlans.note(request.id, account: choice.account)
        let effort = provider == .opencode ? OpenCodeSessionSupport.effort : choice.effort
        let selection = SessionModelSelection(model: choice.model.id, reasoningEffort: effort)
        let rest = choice.remaining.map { ", Rest \(Int($0)) % über Schwelle \(Int(choice.threshold)) %" } ?? ""
        let note = "Aufgabenklasse \(taskClass.rawValue): Modellregister wählt \(choice.model.key) auf "
            + "\(choice.accountAlias) (Stufe \(choice.tier), Wert \(choice.value)\(rest))."
        return .init(
            provider: provider, account: choice.account, selection: selection,
            routing: .init(taskClass: taskClass, source: source, selection: selection, note: note),
        )
    }

    /// One service per OpenCode account: the register passes over an account a running service, a start or
    /// another plan under way holds, like the spread (TC#139: it chose the occupied Opencode 1).
    private func registerCandidates(planning delegation: String) -> [RegistryAccount] {
        let plans = CockpitWorkerPlans.live().filter { $0.key != delegation }.values
        return WorkerTaskClassRouting.skippingOccupiedOpenCode(
            automaticCandidates(registryAccounts()), occupied: openCodeOccupiedAccounts().union(plans),
        )
    }

    /// nil: the request names a provider the register does not route (xAI, unknown); `.some(nil)`:
    /// every provider.
    nonisolated static func registryProviderFilter(_ text: String?) -> String?? {
        let name = text?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        if ["", "auto"].contains(name) {
            return .some(nil)
        }
        guard name != "xai", let provider = WorkerProvider(rawValue: name) else { return nil }
        return .some(provider.rawValue)
    }

    /// The worker action on the register's choice, confirmed by the account's catalog and work
    /// reserve; nil hands the request back to the D1 path.
    func registryWorkerAction(
        _ route: RegistryWorkerRoute, request: DelegationRequest, lead: WorkspaceSession, project: PersistedProject,
        jev: LeadJevClass?,
    ) async -> OrchestratorAction? {
        do {
            // The same provider the route's register read the binding with (Claude for routine and demanding).
            let filter = Self.registryProviderFilter(request.provider) ?? nil
            let named = route.routing.taskClass.flatMap { WorkerTaskClassRouting.registerProvider($0, named: filter) }
            let binding = automaticWorkerAccount(provider: named ?? filter, projectID: project.id, parent: lead)
            guard route.spread || CockpitAutomaticAccountSelection.registerPermits(route.account, boundTo: binding)
            else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            var action = try Self.projectLeadWorkerAction(
                request, lead: lead, project: project, provider: route.provider.rawValue,
            )
            action.account = route.account.rawValue.uuidString
            let account = try workerExecutionAccount(action, provider: route.provider, parent: nil, explicit: nil)
            let selection = try await confirmedRegistrySelection(
                route, request: request, project: project, account: account,
            )
            await noteLeadRouting(
                request.id, provider: route.provider, selection: selection, routing: route.routing, jev: jev,
            )
            Self.applyLeadSelection(&action, task: request.task, selection: selection, routing: route.routing)
            return action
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

    private func confirmedRegistrySelection(
        _ route: RegistryWorkerRoute, request: DelegationRequest, project: PersistedProject, account: AccountID,
    ) async throws -> SessionModelSelection {
        let selection: SessionModelSelection
        if route.provider == .opencode {
            selection = try openCodeWorkerSelection(
                model: route.selection.model, taskClass: route.routing.taskClass, planFirst: request.planFirst,
                project: project, account: account,
            )
        } else {
            await modelCatalogController.load(accountID: account)
            selection = try WorkerModelCompatibility.delegationSelection(
                model: route.selection.model, reasoning: route.selection.reasoningEffort,
                catalog: modelCatalogController.state(for: account),
            )
        }
        try WorkerModelCompatibility.require(provider: route.provider, model: selection.model)
        return selection
    }

    static func applyLeadSelection(
        _ action: inout OrchestratorAction, task: String, selection: SessionModelSelection,
        routing: WorkerTaskClassRouting.Outcome,
    ) {
        action.model = selection.model
        action.reasoning = selection.reasoningEffort
        action.taskClass = routing.taskClass ?? action.taskClass
        if let taskClass = routing.taskClass {
            let section = WorkerBrief.taskClassSection(taskClass, source: routing.source.rawValue, note: routing.note)
            action.task = (action.task ?? task) + "\n\n" + section
        }
    }
}
