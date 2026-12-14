import CompanionAPI
import CompanionFeature
import CoreDomain
import OrchestrationFeature

extension CockpitRootView {
    func addCompanionNewSessionProjects(
        to snapshot: inout CompanionOrchestratorSnapshot, orchestration: OrchestrationController,
    ) {
        guard automaticProjectLeadInventoryIsReady, orchestration.state.settings.enabled,
              !orchestration.isPaused, CockpitGlobalStopPolicy.shared.workPermit() != nil,
              CockpitCompanion.shared.level >= .steer else { return }
        // The same inventory for every project, read once (build 1909: once per project, TC#81 E5f).
        let accounts = companionNewSessionAccounts
        snapshot.newSessionProjects = projectController.listedProjects
            .filter { $0.kind != .chats && projectController.isReachable($0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .prefix(128).map { .init(id: $0.id.rawValue, name: $0.name, path: $0.canonicalPath, accounts: accounts) }
    }

    /// One authoritative inventory feeds every advertised project. The phone receives only aliases
    /// and stable IDs of profiles that can start work now; it never infers or manufactures accounts.
    var companionNewSessionAccounts: [CompanionSessionAccount] {
        let codex = accountController.accounts.compactMap { account -> CompanionSessionAccount? in
            let usage = usageController.state(for: account.id)
            guard account.status.permitsSessionCreation,
                  CockpitAccountWorkReserve.shared.blocked[account.id] == nil,
                  Self.exhaustedUntil(usage) == nil || CockpitAccountWorkReserve.creditsAvailable(usage)
            else { return nil }
            let provider: String
            switch account.usageProvider ?? .codex {
            case .codex: provider = "codex"
            case .deepseek: provider = "deepseek"
            case .xai: return nil
            }
            return .init(id: account.id.rawValue, name: account.alias, provider: provider)
        }
        let claude: [CompanionSessionAccount] = ClaudeAccountsController.shared.accounts.compactMap {
            guard CockpitAccountWorkReserve.shared.blocked[$0.id] == nil else { return nil }
            return CompanionSessionAccount(id: $0.id.rawValue, name: $0.alias, provider: "claude")
        }
        return (codex + claude).sorted {
            if $0.provider != $1.provider {
                return $0.provider < $1.provider
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
