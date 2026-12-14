import CompanionAPI
import CoreDomain

extension CockpitRootView {
    var summaryCoordinatorAccount: AccountID? {
        guard let settings = orchestration?.state.settings else { return nil }
        return settings.modelStrategy.selection?.effectiveProvider == .claudeCode
            ? ClaudeCoordinatorAccount.account?.id : settings.orchestratorAccountID
    }

    /// Use the configured coordinator model, rather than the source session or the cheaper routine model.
    var summaryDefaultTarget: CompanionSummaryTarget? {
        summaryDefaultTarget(among: summaryTargets)
    }

    func summaryDefaultTarget(among summaryTargets: [CompanionSummaryTarget]) -> CompanionSummaryTarget? {
        guard let settings = orchestration?.state.settings else { return nil }
        let selection = settings.modelStrategy.selection
        guard let account = summaryCoordinatorAccount else { return nil }
        let targets = summaryTargets.filter { $0.accountID == account.rawValue }
        if let model = selection?.model, !model.isEmpty {
            return targets.first { $0.model == model }
        }
        let provider = summaryProviders.first { $0.accounts.contains { $0.id == account } }
        let choices = provider?.choices(RuntimeProviderCatalog.models(from: modelCatalogController.state(for: account)))
        let model = choices?.first(where: \.isDefault)?.id ?? choices?.first?.id
        return targets.first { $0.model == model }
    }
}
