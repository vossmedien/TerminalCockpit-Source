import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import SessionFeature

/// A project lead's model under a dynamic coordinator strategy on Claude (user decision 9.11.2026, TC#42):
/// the register ranks the lead like demanding work on the lead's account, Opus by default and Fable only
/// where Fable is the configured model (user rule 23.11.2026, TC#155); the configured effort stays. A fixed
/// strategy is the user's explicit choice and stays as configured (lead direction 9.11.2026); the configured
/// model is also the fallback when the register has no candidate. Running leads are never switched here.
enum CockpitLeadRegisterModel {
    /// Every account with its live quota windows (`registryAccounts`), supplied by the first window
    /// like the register's refresh; nil until then, which keeps the configured coordinator model.
    @MainActor static var liveAccounts: (@MainActor () -> [RegistryAccount])?

    static func selection(
        configured: SessionModelSelection?, strategy: OrchestrationModelStrategy?, account: RegistryAccount?,
        models: [RegistryModel], learning: ModelCapabilityLearning, now: Date,
    ) -> SessionModelSelection? {
        guard let configured, let strategy, strategy.kind == .automatic,
              strategy.selection?.effectiveProvider == .claudeCode, let account else { return configured }
        var policy = policy
        let explicitTop = namesTop(configured.model)
        policy.topNamed = explicitTop
        let taskClass: DelegationTaskClass = explicitTop ? .demanding : .routine
        let decision = WorkerModelSelector.choose(
            taskClass, models: eligible(models, configured: configured.model), accounts: [account],
            learning: learning, policy: policy, now: now,
        )
        guard let model = decision.choice?.model.id else { return configured }
        return .init(model: model, reasoningEffort: configured.reasoningEffort)
    }

    /// Opus is the default and Fable only an explicit choice (user rule 23.11.2026, TC#155): the register
    /// picks a top-tier family (Fable) only when the configured model is one itself. It took
    /// `claude-fable-5-2[1m]` for the coordinator twice although Opus was configured. Name-based through
    /// `ModelCapabilityPrior`, so a learned tier cannot lift Opus out of the choice.
    static func eligible(_ models: [RegistryModel], configured: String) -> [RegistryModel] {
        namesTop(configured) ? models : models.filter { $0.priorTier != .top }
    }

    private static func namesTop(_ configured: String) -> Bool {
        ModelCapabilityPrior.tier(id: configured, name: "", isDefault: false, isFree: false) == .top
    }

    /// Whether a running Claude lead on `model` stands where the register may lead under a dynamic
    /// Claude strategy: a Claude model it admits like demanding work. Upkeep keeps such a lead; a lead on
    /// Fable stays only where Fable is the configured model (TC#155); a changed quota never switches it.
    static func admits(
        _ model: String?, strategy: OrchestrationModelStrategy?, models: [RegistryModel],
        learning: ModelCapabilityLearning,
    ) -> Bool {
        guard let model, let strategy, strategy.kind == .automatic,
              strategy.selection?.effectiveProvider == .claudeCode,
              let configured = strategy.selection?.model
        else { return false }
        let pool = eligible(models, configured: configured)
        guard let entry = pool.first(where: { $0.provider == policy.provider && $0.id == model }) else {
            return false
        }
        let taskClass: DelegationTaskClass = namesTop(configured) ? .demanding : .routine
        return learning.tier(entry) >= WorkerModelSelector.requiredTier(taskClass, policy: policy)
    }

    /// The register's lead model where `catalog` offers it with that effort; else nil, the configured one.
    static func confirmed(_ chosen: SessionModelSelection, catalog: ModelCatalogState?) -> SessionModelSelection? {
        try? WorkerModelCompatibility.delegationSelection(
            model: chosen.model, reasoning: chosen.reasoningEffort, catalog: catalog,
        )
    }

    /// `wanted` where `offered` lists it or lists nothing; else the nearest offered level, the higher
    /// one at equal distance (a coordinator never starts on an effort its model does not offer).
    static func offeredEffort(_ wanted: String?, offered: [String]) -> String? {
        guard let wanted, !offered.isEmpty, !offered.contains(wanted) else { return wanted }
        let order = WorkerModelCompatibility.effortOrder
        guard let rank = order.firstIndex(of: wanted) else { return offered.first }
        let ranked = offered.compactMap { effort in order.firstIndex(of: effort).map { (effort, $0) } }
        let nearest = ranked.min { (abs($0.1 - rank), -$0.1) < (abs($1.1 - rank), -$1.1) }
        return nearest?.0 ?? offered.first
    }

    /// Claude's models only, preferring routine coordination tier (Sonnet) over Opus unless explicitly configured
    /// (TC#321).
    private static var policy: WorkerModelPolicy {
        var policy = WorkerModelPolicy(cheaperBeyondMechanical: true, isCustomerProject: true, freeClasses: [])
        policy.provider = WorkerProvider.claude.rawValue
        return policy
    }
}

extension CockpitRootView {
    /// What a new lead on `account` starts with: `projectLeadConfiguredSelection`, through the register
    /// under a dynamic Claude strategy (`CockpitLeadRegisterModel`). Not yet confirmed by the catalog.
    func projectLeadSelection(on account: AccountID) -> SessionModelSelection? {
        let strategy = orchestration?.state.settings.modelStrategy
        let registry = CockpitModelRegistry.shared
        return CockpitLeadRegisterModel.selection(
            configured: Self.projectLeadConfiguredSelection(strategy), strategy: strategy,
            account: registryAccounts().first { $0.id == account }, models: registry.registry.models,
            learning: registry.learning, now: Date(),
        )
    }

    /// The register's lead model once `account`'s catalog offers it with the configured effort; else
    /// `configured` unchanged, which the start checks as before.
    func confirmedLeadSelection(
        on account: AccountID, configured: SessionModelSelection,
    ) async -> SessionModelSelection {
        guard let chosen = projectLeadSelection(on: account), chosen != configured else { return configured }
        await modelCatalogController.load(accountID: account)
        let catalog = modelCatalogController.state(for: account)
        guard let confirmed = CockpitLeadRegisterModel.confirmed(chosen, catalog: catalog) else { return configured }
        let line = "project lead model from register: \(confirmed.model)/\(confirmed.reasoningEffort)"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        return confirmed
    }

    /// A lead moving at its limit: the register's lead model where the target offers it, else the
    /// configured one, else the class choice (`CockpitCrossProviderFallback.leadChoice`).
    func leadLimitChoice(
        _ choice: CockpitLimitSwitch.Choice, offered: [NewSessionTaskRequest.Candidate.Model],
    ) -> CockpitLimitSwitch.Choice {
        let configured = Self.projectLeadConfiguredSelection(orchestration?.state.settings.modelStrategy)
        for selection in [projectLeadSelection(on: choice.accountID), configured] {
            let led = CockpitCrossProviderFallback.leadChoice(choice, configured: selection, offered: offered)
            if led != choice {
                return led
            }
        }
        return choice
    }
}

/// The coordinator's side of the register (TC#42): ranked like a lead on its Claude account.
public extension OrchestrationRuntimeRouter {
    /// The register's choice where the coordinator's login lists it, with the configured effort or the
    /// nearest one the model offers; else nil, the configured model.
    func claudeRegisterCoordinatorModel(configured: OrchestrationModelSelection) async
        -> OrchestrationModelSelection? {
        let chosen = await MainActor.run { () -> RegistryModel? in
            let registry = CockpitModelRegistry.shared
            guard let id = ClaudeCoordinatorAccount.account?.id,
                  let account = CockpitLeadRegisterModel.liveAccounts?().first(where: { $0.id == id })
            else { return nil }
            let lead = SessionModelSelection(model: configured.model, reasoningEffort: configured.reasoningEffort ?? "")
            let model = CockpitLeadRegisterModel.selection(
                configured: lead, strategy: .init(kind: .automatic, selection: configured), account: account,
                models: registry.registry.models, learning: registry.learning, now: Date(),
            )?.model
            return registry.registry.models.first { $0.provider == WorkerProvider.claude.rawValue && $0.id == model }
        }
        guard let chosen, chosen.id != configured.model, await claudeCoordinatorModelIDs().contains(chosen.id)
        else { return nil }
        var registered = configured
        registered.model = chosen.id
        registered.reasoningEffort = CockpitLeadRegisterModel.offeredEffort(
            configured.reasoningEffort, offered: chosen.efforts,
        )
        let line = "coordinator model from register: \(chosen.id)/\(registered.reasoningEffort ?? "-")"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        return registered
    }
}
