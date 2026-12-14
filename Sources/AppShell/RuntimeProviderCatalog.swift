import AntigravityAdapter
import CodexAPI
import CoreDomain
import ModelFeature
import OpenCodeAdapter

/// One account a provider offers for a switch.
struct RuntimeAccountChoice: Identifiable, Hashable {
    let id: AccountID
    let name: String
    var unavailableReason: String?
}

/// One model with the reasoning efforts it accepts.
struct RuntimeModelChoice: Identifiable, Hashable {
    let id: String
    let title: String
    let efforts: [String]
    let defaultEffort: String?
    var isDefault = false
}

/// What a switch needs to know about one provider: its accounts, the offline models it may run
/// while an account's catalog is unavailable and, where its sessions accept more efforts than its
/// catalog lists, those efforts. Every provider's models come from the account's live catalog
/// (`ModelCatalogController`).
struct RuntimeProviderEntry: Identifiable {
    let id: RuntimeProviderID
    let title: String
    let accounts: [RuntimeAccountChoice]
    var sessionEfforts: [String]?
    var fallbackModels: [RuntimeModelChoice] = []
    /// A native thread can only move to a provider whose account has a managed native profile.
    /// OpenCode has one fixed launch profile and no native thread transfer; it is started as a new
    /// session/delegation instead. The switch sheets use this to stay truthful.
    var supportsThreadTransfer = true

    /// The catalog's models, or the offline list for an empty catalog, with the efforts a session
    /// of this provider accepts.
    func choices(_ loaded: [RuntimeModelChoice]) -> [RuntimeModelChoice] {
        let models = loaded.isEmpty ? fallbackModels : loaded
        guard let sessionEfforts else { return models }
        return models.map {
            RuntimeModelChoice(
                id: $0.id, title: $0.title, efforts: sessionEfforts, defaultEffort: $0.defaultEffort,
                isDefault: $0.isDefault,
            )
        }
    }
}

/// The providers the cockpit can run, described in one place. A new provider adds a title, how
/// its accounts are recognised and where its models come from; the switch sheet stays the same.
@MainActor
enum RuntimeProviderCatalog {
    /// "ultracode" is Claude Code's own effort: xhigh, and Claude plans a workflow per task.
    static let claudeEfforts = ["low", "medium", "high", "xhigh", "max", "ultracode"]

    /// Only providers with at least one usable account are offered. `openCodeAccounts` is injectable
    /// so tests never depend on this machine's stored list.
    static func entries(
        codexAccounts: [CodexAccountDescriptor], deepSeekAccountIDs: Set<AccountID>,
        claudeAccounts: [CodexAccountDescriptor],
        openCodeAvailable: Bool = OpenCodeSessionSupport.isInstalled,
        openCodeAccounts: [OpenCodeAccountIdentity] = OpenCodeAccountStore.load(),
        antigravityAccounts: [AntigravityAccount] = AntigravityAccountsController.shared.accounts,
    ) -> [RuntimeProviderEntry] {
        let openAI = codexAccounts.filter { !deepSeekAccountIDs.contains($0.id) }
        let deepSeek = codexAccounts.filter { deepSeekAccountIDs.contains($0.id) }
        var entries = [
            RuntimeProviderEntry(id: .codex, title: title(.codex), accounts: choices(openAI)),
            RuntimeProviderEntry(
                id: .claude, title: title(.claude),
                accounts: choices(claudeAccounts),
                sessionEfforts: claudeEfforts,
                fallbackModels: ClaudeModelCatalog.fallbackChoices,
            ),
            RuntimeProviderEntry(id: .deepSeek, title: title(.deepSeek), accounts: choices(deepSeek)),
        ].filter { !$0.accounts.isEmpty }
        if openCodeAvailable, !openCodeAccounts.isEmpty {
            entries.append(openCodeEntry(openCodeAccounts))
        }
        if !antigravityAccounts.isEmpty {
            entries.append(RuntimeProviderEntry(
                id: .antigravity,
                title: title(.antigravity),
                accounts: antigravityAccounts.map { RuntimeAccountChoice(id: $0.id, name: $0.alias) },
                sessionEfforts: AntigravityLaunchPlanner.efforts,
                fallbackModels: AntigravityModelCatalog.fallbackChoices,
                supportsThreadTransfer: false,
            ))
        }
        return entries
    }

    /// OpenCode offers one entry per configured account; each has its own login, home and models
    /// (`opencode models`). The caller decides availability (`openCodeAvailable`) so tests do not
    /// depend on this machine's installation.
    private static func openCodeEntry(_ accounts: [OpenCodeAccountIdentity]) -> RuntimeProviderEntry {
        RuntimeProviderEntry(
            id: .openCode, title: title(.openCode),
            accounts: accounts.map { RuntimeAccountChoice(id: $0.id, name: $0.alias) },
            sessionEfforts: [OpenCodeSessionSupport.effort],
            supportsThreadTransfer: false,
        )
    }

    static func title(_ provider: RuntimeProviderID) -> String {
        RuntimeProviderDescriptor.of(provider)?.title ?? provider.rawValue.capitalized
    }

    /// The short name the iPhone uses for a session and a model choice; its list has no room for
    /// the Mac's full descriptor titles ("OpenAI · Codex", "DeepSeek · Codex").
    static func companionTitle(_ provider: RuntimeProviderID) -> String {
        switch provider {
        case .codex: "Codex"
        case .claude: "Claude"
        case .deepSeek: "DeepSeek"
        case .openCode: "OpenCode"
        case .antigravity: "Google AI"
        default: title(provider)
        }
    }

    /// The instruction file each provider's CLI reads in its working folder; AGENTS.md is the open
    /// convention, Claude Code reads its own.
    static func instructionFile(_ provider: RuntimeProviderID) -> String {
        RuntimeProviderDescriptor.of(provider)?.instructionFile ?? "AGENTS.md"
    }

    /// Memory packs hand extra memory folders to the Codex CLI's memory server. Claude Code keeps
    /// its own memory and takes no pack.
    static func supportsMemoryPacks(_ provider: RuntimeProviderID) -> Bool {
        RuntimeProviderDescriptor.of(provider)?.supportsMemoryPacks ?? true
    }

    /// Every instruction file a folder needs so any provider's worker finds its rules there.
    static var instructionFiles: [String] {
        Array(Set(RuntimeProviderDescriptor.all.map(\.instructionFile))).sorted()
    }

    /// The provider an account belongs to, until sessions store it themselves. `openCodeAccounts` is
    /// injectable so a test never depends on this machine's stored list.
    static func provider(
        of accountID: AccountID, deepSeekAccountIDs: Set<AccountID>,
        openCodeAccounts: [OpenCodeAccountIdentity] = OpenCodeAccountStore.load(),
    ) -> RuntimeProviderID {
        if ClaudeAccountsController.shared.isAPI(accountID) || ClaudeSessionSupport.isClaude(accountID) {
            return .claude
        }
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID)
            || openCodeAccounts.contains(where: { $0.id == accountID }) {
            return .openCode
        }
        if AntigravitySessionSupport.isAntigravityAccount(accountID) {
            return .antigravity
        }
        return deepSeekAccountIDs.contains(accountID) ? .deepSeek : .codex
    }

    /// Models from an account's live catalog; hidden models stay hidden.
    static func models(from state: ModelCatalogState?)
        -> [RuntimeModelChoice] {
        guard case let .available(snapshot) = state else { return [] }
        return models(from: snapshot.models)
    }

    static func models(from options: [CodexModelOption]) -> [RuntimeModelChoice] {
        options.filter { !$0.hidden }.map { option in
            RuntimeModelChoice(
                id: option.model, title: option.displayName, efforts: option.reasoningOptions.map(\.effort),
                defaultEffort: option.defaultReasoningEffort, isDefault: option.isDefault,
            )
        }
    }

    /// The configured model stays selectable when the catalog does not (or no longer) list it.
    static func withCurrent(
        _ models: [RuntimeModelChoice], current: String?, efforts: [String],
    ) -> [RuntimeModelChoice] {
        guard let current, !current.isEmpty, !models.contains(where: { $0.id == current }) else { return models }
        let title = String(localized: "\(current) · aktuell", bundle: .main)
        return models + [RuntimeModelChoice(id: current, title: title, efforts: efforts, defaultEffort: efforts.first)]
    }

    /// The models every loaded catalog lists, each with the efforts all of them accept; an empty
    /// catalog (not loaded or unavailable) does not narrow the choice.
    static func shared(_ catalogs: [[RuntimeModelChoice]]) -> [RuntimeModelChoice] {
        let loaded = catalogs.filter { !$0.isEmpty }
        guard let first = loaded.first else { return [] }
        return loaded.dropFirst().reduce(first) { shared, catalog in
            shared.compactMap { choice in
                guard let other = catalog.first(where: { $0.id == choice.id }) else { return nil }
                let efforts = choice.efforts.filter(other.efforts.contains)
                let effort = choice.defaultEffort.flatMap { efforts.contains($0) ? $0 : nil } ?? efforts.first
                return RuntimeModelChoice(
                    id: choice.id, title: choice.title, efforts: efforts, defaultEffort: effort,
                    isDefault: choice.isDefault,
                )
            }
        }
    }

    private static func choices(_ accounts: [CodexAccountDescriptor]) -> [RuntimeAccountChoice] {
        accounts.map { account in
            var choice = RuntimeAccountChoice(id: account.id, name: account.name)
            let controller = ClaudeAccountsController.shared
            if controller.isAPI(account.id) {
                if controller.account(account.id) == nil {
                    choice.unavailableReason = String(localized: "Account nicht verfügbar", bundle: .main)
                } else {
                    switch controller.apiKeyStates[account.id] {
                    case .missing:
                        choice.unavailableReason = String(localized: "API-Schlüssel fehlt", bundle: .main)
                    case .unavailable:
                        choice.unavailableReason = String(localized: "Schlüsselbund nicht verfügbar", bundle: .main)
                    case .stored, nil: break // Unknown state is checked by requireAPIKey before any launch.
                    }
                }
            }
            return choice
        }
    }
}

extension WorkspaceSession {
    /// Where this session runs now, as a switch target.
    func runtimeTarget(deepSeekAccountIDs: Set<AccountID>) -> SessionRuntimeTarget {
        let resolvedProvider: RuntimeProviderID = provider == .codex && deepSeekAccountIDs.contains(accountID)
            ? .deepSeek : provider
        return SessionRuntimeTarget(
            provider: resolvedProvider,
            accountID: accountID, model: model, reasoningEffort: reasoning.isEmpty ? nil : reasoning,
        )
    }
}

extension RuntimeProviderCatalog {
    /// The model a provider starts with when a switch names the provider but no model: the catalog's
    /// marked default, else its first offered one, else the provider's shipped fallback. The source's
    /// model does not exist on another provider, so inheriting it made every such switch fail with
    /// "kein Ersatzmodell gewählt".
    static func standardModel(for provider: RuntimeProviderID, models: [RuntimeModelChoice])
        -> RuntimeModelChoice? {
        let usable = models.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let marked = usable.first(where: \.isDefault) {
            return marked
        }
        if let first = usable.first {
            return first
        }
        let fallback = fallbackModels(forProvider: provider)
        return fallback.first(where: \.isDefault) ?? fallback.first
    }

    static func fallbackModels(forProvider provider: RuntimeProviderID) -> [RuntimeModelChoice] {
        if provider == .antigravity {
            return AntigravityModelCatalog.fallbackChoices
        }
        guard let shipped = workerProvider(provider) else { return [] }
        return fallbackModels(for: shipped)
    }

    /// The provider as the worker catalog names it; nil for a provider without shipped models.
    static func workerProvider(_ provider: RuntimeProviderID) -> WorkerProvider? {
        switch provider.rawValue {
        case RuntimeProviderID.claude.rawValue: .claude
        case RuntimeProviderID.deepSeek.rawValue: .deepseek
        case RuntimeProviderID.codex.rawValue: .codex
        case RuntimeProviderID.openCode.rawValue: .opencode
        case RuntimeProviderID.antigravity.rawValue: .antigravity
        default: nil
        }
    }

    /// The models a provider may run while its account catalog is unavailable. Codex and OpenCode
    /// list live; DeepSeek and Claude ship their levels with the app.
    static func fallbackModels(for provider: WorkerProvider) -> [RuntimeModelChoice] {
        switch provider {
        case .claude:
            ClaudeModelCatalog.fallbackChoices
        case .deepseek:
            [
                RuntimeModelChoice(
                    id: "deepseek-flash", title: "DeepSeek Flash", efforts: ["low", "high", "max"],
                    defaultEffort: "high", isDefault: true,
                ),
            ]
        case .antigravity:
            AntigravityModelCatalog.fallbackChoices
        case .codex, .opencode:
            []
        }
    }
}
