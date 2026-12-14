import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature

extension CockpitRootView {
    /// The target account's confirmed models with their recorded data policies, so a paid profile is
    /// confirmed like a free one (K6, D1). OpenCode answers from the account's own live list, the
    /// free catalog supplies the recorded policies, and every other provider from its account catalog.
    /// `live` is injectable so a test can prove the chosen account's list is the one that counts.
    func spendingCatalog(
        _ provider: WorkerProvider?, account: AccountID?,
        live: @Sendable (AccountID) async -> [OpenCodeLiveModel] = { account in
            await OpenCodeSessionSupport.modelCatalog(for: account).models()
        },
    ) async -> [SpendingModel] {
        guard let provider else { return [] }
        if provider == .opencode {
            let policies = OpenCodeModelPolicies.bundled
            // The target account's own list: a second account may report other Go models or none.
            // Without a named account it is the one an automatic start would take (first signed-in);
            // without any, the free catalog below answers.
            var target = account
            if target == nil {
                target = await Task.detached(priority: .userInitiated) {
                    OpenCodeSessionSupport.configuredAccountIDs().first
                }.value
            }
            var models: [OpenCodeLiveModel] = []
            if let target {
                models = await live(target)
            }
            if !models.isEmpty {
                return models.map { model in
                    SpendingModel(
                        provider: WorkerProvider.opencode.rawValue, id: model.qualifiedID,
                        efforts: Self.spendingEfforts(for: model), dataPolicy: policies.policy(for: model.modelID),
                        isFree: model.isFree,
                    )
                }
            }
            return OpenCodeFreeModels.shared.models.map {
                SpendingModel(
                    provider: WorkerProvider.opencode.rawValue, id: $0.id, efforts: $0.reasoningEfforts,
                    dataPolicy: $0.dataPolicy, isFree: true,
                )
            }
        }
        guard let account else { return [] }
        await modelCatalogController.load(accountID: account)
        guard case let .available(snapshot) = modelCatalogController.state(for: account) else { return [] }
        return snapshot.visibleModels.map {
            // Own subscription/API accounts carry no third-party policy record; their boundary is the
            // project's data class and the customer-project rule (W4).
            SpendingModel(
                provider: provider.rawValue, id: $0.model,
                efforts: $0.reasoningOptions.map(\.effort), dataPolicy: nil, isFree: false, isOwnProvider: true,
            )
        }
    }

    /// The OpenCode CLI launches every model with one effort; the catalog names it so a profile can
    /// be confirmed against it.
    static func spendingEfforts(for model: OpenCodeLiveModel) -> [String] {
        model.providerPrefix == "opencode" || model.providerPrefix == "opencode-go"
            ? [OpenCodeSessionSupport.effort] : []
    }

    /// The profile's subscription filter reads the existing account projection, not a new price list.
    /// OpenCode accounts are never billed per use, so `subscriptionOnly` admits them (blocker 1).
    func isSubscriptionAccount(_ provider: WorkerProvider?, account: AccountID?) -> Bool {
        guard let provider else { return true }
        let isAPI: Bool? = switch provider {
        case .opencode, .antigravity: nil
        case .claude: account.flatMap { ClaudeAccountsController.shared.account($0)?.isAPI }
        default: registryAccounts().first { $0.id == account }?.isAPI
        }
        return SpendingAccountRule.isSubscription(provider: provider.rawValue, accountIsAPI: isAPI)
    }

    /// In the saving mode the plan's result is the profile: the table's more expensive model is
    /// replaced before the check, instead of being routed and then refused (point 4). The rule below
    /// then confirms that exactly this profile may start. A recorded one-off approval is for a more
    /// expensive run, so its plan stays; replacing it here consumed the approval without ever running
    /// the approved model (review 5, point 7). A provider change drops the foreign account, because
    /// the profile's provider chooses its own (point 2).
    func spendingAdjusted(
        _ action: OrchestratorAction, delegation: String, projectID: String?, strictBinding: Bool = false,
    ) -> OrchestratorAction {
        guard let settings = orchestration?.state.settings else { return action }
        return Self.spendingAdjusted(
            action, delegation: delegation, projectID: projectID, settings: settings, strictBinding: strictBinding,
        )
    }

    /// The pure rule: in the saving mode the plan's result is the profile, so a more expensive table
    /// result never runs. With `strictBinding` (project-wide account binding or explicit justified
    /// provider/account, TC#306), saving mode never silently rewrites to another provider: `action` stays
    /// unchanged so `requireSpendingAllowed` either grants it or visibly declines. Kept static so the
    /// rule is testable without a view.
    static func spendingAdjusted(
        _ action: OrchestratorAction, delegation: String, projectID: String?, settings: OrchestrationSettings,
        strictBinding: Bool = false,
    ) -> OrchestratorAction {
        guard settings.effectiveSpendingMode == .saving, let profile = settings.workerProfile else { return action }
        if let grant = settings.spendingEscalation,
           grant.permits(delegation: delegation, projectID: projectID) {
            return action
        }
        let switchesProvider = action.provider?.caseInsensitiveCompare(profile.providerID) != .orderedSame
        if strictBinding, switchesProvider {
            return action
        }
        var adjusted = action
        if switchesProvider {
            adjusted.account = nil
        }
        adjusted.provider = profile.providerID
        // An OpenCode profile names a tier, not one fixed model: Go runs while its allowance is open and the
        // free model substitutes (ADR 0039, 12.11.2026). Leaving the model unset lets the one
        // router choose at planning and at the effect; the profile check admits either tier.
        adjusted.model = profile.providerID.lowercased() == "opencode" ? nil : profile.modelID
        adjusted.reasoning = profile.effort
        return adjusted
    }

    /// The receipt's own record of the mode, profile and data class; the one place (SPAR-AC-10).
    func noteDelegationSpending(_ delegation: String, classification: ProjectDataClassification) {
        guard let settings = orchestration?.state.settings else { return }
        let inbox = DelegationInbox.standard
        Task.detached(priority: .utility) {
            inbox.noteDelegationSpending(id: delegation, settings: settings, classification: classification)
        }
    }

    /// A planning check reserves the approval for its delegation; the effect check consumes it. Both
    /// stay bound to the delegation and the project, so a parallel start never uses it (D4). Returns
    /// false when another delegation already holds or consumed it (review 6, point 6).
    func applySpendingEscalation(
        delegation: String, projectID: String?, stage: SpendingStage, consume: Bool = true,
        required: Bool = false,
    ) async -> Bool {
        // `required` is the escalation that the decision above already relied on. A revocation that
        // happened while the catalog was loading must refuse the run, not let it start unapproved
        // (review 7, W5). A start that needs no approval is unaffected.
        guard let orchestration, orchestration.state.settings.spendingEscalation != nil else { return !required }
        return await orchestration.claimSpendingEscalation(
            delegation: delegation, projectID: projectID, consume: consume && stage == .effect,
        )
    }
}
