import CoreDomain
import Foundation

extension CockpitRootView {
    /// An account's models for a picker, from its catalog after a load (a fresh catalog is reused).
    func loadRuntimeModels(_ accountID: AccountID) async -> [RuntimeModelChoice] {
        await modelCatalogController.load(accountID: accountID)
        let loaded = RuntimeProviderCatalog.models(from: modelCatalogController.state(for: accountID))
        guard loaded.isEmpty else { return loaded }
        if AntigravitySessionSupport.isAntigravityAccount(accountID) {
            return AntigravityModelCatalog.fallbackChoices
        }
        // A provider whose account catalog cannot be queried still has documented offline models.
        // Without them every switch onto it failed with "no model confirmed" (28.10.2026).
        return RuntimeProviderCatalog.fallbackModels(for: runtimeProvider(of: accountID))
    }

    /// Which engine an account belongs to, resolved without a request context.
    func runtimeProvider(of accountID: AccountID) -> WorkerProvider {
        if ClaudeAccountsController.shared.account(accountID) != nil {
            return .claude
        }
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID) {
            return .opencode
        }
        return accountController.accounts.first(where: { $0.id == accountID })?.usageProvider == .deepseek
            ? .deepseek : .codex
    }

    /// Keeps every account's model catalog current for the pickers: a minute after the start,
    /// then hourly, one account after another. The catalog router decides whether an account is
    /// due (every six hours) and backs off after a failure, so this never floods a provider.
    func refreshModelCatalogsPeriodically() async {
        try? await Task.sleep(for: .seconds(60))
        // Abfrageschleife: Modellkatalog der Anbieter (30-60 min), kein Push; seltener Takt, keine Kosten in Ruhe.
        while !Task.isCancelled {
            let accounts = accountController.accounts.filter(\.status.permitsSessionCreation).map(\.id)
                + ClaudeAccountsController.shared.accounts.map(\.id)
            // Same hourly pass, first: Claude logins, with the inbox warning three days before their end (TC#98).
            await ClaudeAccountsController.shared.refreshLoginsAndWarn(inbox: automation?.inboxProjection)
            for accountID in accounts where !Task.isCancelled {
                await modelCatalogController.load(accountID: accountID)
            }
            try? await Task.sleep(for: .seconds(3600))
        }
    }
}
