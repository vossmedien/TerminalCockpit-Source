import AccountFeature
import AntigravityAdapter
import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OpenCodeAdapter
import UsageFeature

/// The register's live inputs: every account's catalog and its quota windows as last reported.
extension CockpitRootView {
    /// Every account's catalog (Codex/OpenAI and DeepSeek `model/list`, Claude's `.claude.json`) and
    /// OpenCode's free catalog into the register. `force` asks the providers again; otherwise the
    /// catalog router's own cache age applies.
    func refreshModelRegistry(force: Bool) async {
        let now = Date()
        var fresh: [RegistryModel] = []
        var answered = Set<String>()
        for (id, provider) in registryCatalogAccounts() {
            await modelCatalogController.load(accountID: id, forceRefresh: force)
            guard case let .available(snapshot) = modelCatalogController.state(for: id) else { continue }
            answered.insert(provider.rawValue)
            fresh += snapshot.visibleModels.map { RegistryModel.catalog($0, provider: provider.rawValue, seen: now) }
        }
        let free = OpenCodeFreeModels.shared.models
        if !free.isEmpty {
            answered.insert(WorkerProvider.opencode.rawValue)
            fresh += free.map { RegistryModel.free($0, provider: WorkerProvider.opencode.rawValue, seen: now) }
        }
        await CockpitModelRegistry.shared.adopt(fresh: fresh, answered: answered, now: now)
    }

    /// Accounts that run workers automatically; xAI starts only when its account is named.
    private func registryCatalogAccounts() -> [(AccountID, WorkerProvider)] {
        let codex = accountController.accounts.compactMap { profile -> (AccountID, WorkerProvider)? in
            Self.registryProvider(profile).map { (profile.id, $0) }
        }
        return codex + ClaudeAccountsController.shared.accounts.map { ($0.id, .claude) }
            + AntigravityAccountsController.shared.accounts.map { ($0.id, .antigravity) }
    }

    nonisolated static func registryProvider(_ profile: ManagedAccountProfile) -> WorkerProvider? {
        switch profile.usageProvider ?? .codex {
        case .codex: .codex
        case .deepseek: .deepseek
        case .xai: nil
        }
    }

    /// Every account a worker may start on now, with its catalog's models and its quota windows.
    func registryAccounts(now: Date = Date()) -> [RegistryAccount] {
        let blocked = CockpitAccountWorkReserve.shared.blocked
        let groups = CockpitAccountFallbackGroups.load()
        let threshold = { id in Double(Self.newStartThreshold(id, groups: groups)) }
        let codex = accountController.accounts.compactMap { profile -> RegistryAccount? in
            guard let provider = Self.registryProvider(profile), profile.status.permitsSessionCreation else {
                return nil
            }
            let usage = usageController.state(for: profile.id)
            return RegistryAccount(
                id: profile.id, provider: provider.rawValue, alias: profile.alias,
                isAPI: provider == .codex && Self.billsPerUse(profile.status),
                reservePercent: Double(profile.workReservePercent ?? 0), reserved: blocked[profile.id] != nil,
                hasCredits: CockpitAccountWorkReserve.creditsAvailable(usage),
                models: registryModels(profile.id), windows: Self.quotaWindows(usage),
                switchThresholdPercent: threshold(profile.id),
            )
        }
        let claude = ClaudeAccountsController.shared.accounts.map { account in
            RegistryAccount(
                id: account.id, provider: WorkerProvider.claude.rawValue, alias: account.alias, isAPI: account.isAPI,
                reservePercent: Double(account.workReservePercent ?? 0), reserved: blocked[account.id] != nil,
                models: registryModels(account.id, fallback: Set(ClaudeModelOptions.base.map(\.id))),
                windows: Self.quotaWindows(CockpitUsageBridge.shared.claude[account.id.rawValue.uuidString], now: now),
                switchThresholdPercent: threshold(account.id),
            )
        }
        return codex + claude + openCodeRegistryAccounts(now: now) + antigravityRegistryAccounts(now: now)
    }

    private func antigravityRegistryAccounts(now: Date) -> [RegistryAccount] {
        guard AntigravityExecutableLocator.locate() != nil else { return [] }
        let blocked = CockpitAccountWorkReserve.shared.blocked
        let groups = CockpitAccountFallbackGroups.load()
        let fallbackModels = Set(AntigravityModelCatalog.fallbackLiveModels.map(\.id))
        return AntigravityAccountsController.shared.accounts.compactMap { account in
            Self.antigravityRegistryAccount(
                account, models: registryModels(account.id, fallback: fallbackModels),
                usage: usageController.state(for: account.id),
                authState: AntigravityAccountsController.shared.authStates[account.id],
                blocked: blocked[account.id] != nil,
                switchThreshold: Self.newStartThreshold(account.id, groups: groups), now: now,
            )
        }
    }

    /// One Antigravity account as the model register and quota spread see it (TC#297): signed-out or
    /// missing-CLI accounts stay out; quota comes from `usageController` (`AntigravityUsageReader`) or the
    /// controller's latest `agy usage` probe (five-hour and weekly Gemini windows).
    nonisolated static func antigravityRegistryAccount(
        _ account: AntigravityAccount, models: Set<String>, usage: AccountUsageState?,
        authState: AntigravityAuthState?, blocked: Bool, switchThreshold: Int, now: Date,
    ) -> RegistryAccount? {
        if case .signedOut = authState {
            return nil
        }
        if case .cliMissing = authState {
            return nil
        }
        var windows = quotaWindows(usage, now: now)
        if windows.isEmpty, case let .signedIn(report) = authState {
            let primary = [report.geminiFiveHour, report.geminiWeekly].compactMap(\.self)
            let chosen = primary.isEmpty ? report.windows : primary
            windows = chosen.map {
                QuotaWindow(
                    remainingPercent: $0.remainingPercent,
                    resetsAt: $0.resetsAt,
                    durationMinutes: $0.durationMinutes,
                )
            }
        }
        return RegistryAccount(
            id: account.id, provider: WorkerProvider.antigravity.rawValue, alias: account.alias,
            reservePercent: Double(account.workReservePercent ?? 0), reserved: blocked,
            models: models, windows: windows, switchThresholdPercent: Double(switchThreshold),
        )
    }

    /// Only a ChatGPT login is a subscription; an API key, Amazon Bedrock (Codex app-server `Account` types)
    /// or a provider-managed key bills per use, and like Claude's API accounts the balancer never picks it
    /// automatically (ADR 0040, user rule 27.10.2026).
    nonisolated static func billsPerUse(_ status: CodexAccountStatus) -> Bool {
        switch status {
        case let .signedIn(identity): identity.authenticationType != "chatgpt"
        case .providerManaged: true
        case .reauthenticationRequired, .unavailable: false
        }
    }

    /// A new automatic start on a member of an enabled switch group needs a rest above the group's
    /// threshold, so no worker starts where its session would move on at once. Other accounts keep the
    /// balancer's ranking (near the reserve last, credits allowed) without a cutoff.
    nonisolated static func newStartThreshold(_ id: AccountID, groups: [CockpitAccountFallbackGroup]) -> Int {
        CockpitAccountFallbackGroups.group(of: id, in: groups)?.switchThresholdPercent ?? 0
    }

    private func openCodeRegistryAccounts(now: Date) -> [RegistryAccount] {
        guard OpenCodeSessionSupport.isInstalled else { return [] }
        let groups = CockpitAccountFallbackGroups.load()
        let limited = OpenCodeFreeLimitState.limitedAccounts(now: now)
        let models = OpenCodeFreeModels.shared.models.filter { $0.dataPolicy != .unknown }.map(\.qualifiedID)
        return OpenCodeAccountStore.load().map { account in
            Self.openCodeRegistryAccount(
                account, freeModels: Set(models), usage: usageController.state(for: account.id),
                limited: limited.contains(account.id.rawValue.uuidString),
                switchThreshold: Self.newStartThreshold(account.id, groups: groups), now: now,
            )
        }
    }

    /// One OpenCode account as the register sees it. TC#50: it came without any window, so an account
    /// at its limit ranked as "unconfirmed" and took every mechanical worker. Its two routes have
    /// their own windows (lead decision 10.11.2026). The allowance its console reports is the Go plan's
    /// and holds the Go route only: used up it leaves the free models usable, and reserve, switch
    /// threshold and the receipt's rest apply to that route alone. While its own last turn hit a limit,
    /// one used-up window per free model holds those; the provider exposes no reset for the limit, it
    /// goes with `OpenCodeFreeLimitState`'s entry. An account without any reading stays unconfirmed and
    /// usable. No work reserve entry exists for OpenCode (`CockpitAccountWorkReserve`).
    nonisolated static func openCodeRegistryAccount(
        _ account: OpenCodeAccountIdentity, freeModels: Set<String>, usage: AccountUsageState?, limited: Bool,
        switchThreshold: Int, now: Date,
    ) -> RegistryAccount {
        let minutes = Int(OpenCodeFreeLimitState.window / 60)
        let limits = limited ? freeModels.sorted().map {
            QuotaWindow(remainingPercent: 0, resetsAt: nil, durationMinutes: minutes, model: $0)
        } : []
        let allowance = quotaWindows(usage, now: now).map {
            QuotaWindow(
                remainingPercent: $0.remainingPercent, resetsAt: $0.resetsAt, durationMinutes: $0.durationMinutes,
                model: OpenCodeWorkerRouting.goModel,
            )
        }
        return RegistryAccount(
            id: account.id, provider: WorkerProvider.opencode.rawValue, alias: account.alias,
            reservePercent: Double(account.workReservePercent ?? 0), models: freeModels,
            windows: allowance + limits, switchThresholdPercent: Double(switchThreshold),
        )
    }

    /// Whether the automatic choice passes over this OpenCode account now (`OpenCodeWorkTargets.passedOver`).
    func openCodeAccountIsPassedOver(_ account: AccountID, now: Date = Date()) -> Bool {
        OpenCodeSessionSupport.isOpenCodeAccount(account)
            && OpenCodeWorkTargets.passedOver(openCodeRegistryAccounts(now: now), now: now).contains(account)
    }

    /// Whether the account's Go route is open now (TC#73): a Go account with allowance. The console's
    /// allowance reading proves the Go plan (the catalog lists the Go model for every account), and it
    /// must admit the Go model above reserve and switch threshold. Without a reading the free model takes
    /// the work, so an account without the plan never starts Go by default.
    func openCodeGoRouteOpen(_ account: AccountID, now: Date = Date()) -> Bool {
        guard OpenCodeSessionSupport.isOpenCodeAccount(account),
              let entry = openCodeRegistryAccounts(now: now).first(where: { $0.id == account }),
              entry.windows.contains(where: { $0.model == OpenCodeWorkerRouting.goModel }) else { return false }
        return !AccountBalancer.rank([entry], model: OpenCodeWorkerRouting.goModel, now: now).isEmpty
    }

    private func registryModels(_ id: AccountID, fallback: Set<String> = []) -> Set<String> {
        guard case let .available(snapshot) = modelCatalogController.state(for: id) else { return fallback }
        return Set(snapshot.visibleModels.map(\.model))
    }

    /// Codex/OpenAI and DeepSeek windows that still apply. A stale report keeps only windows with a
    /// known reset, so an old "used up" without a time never holds an account for good.
    nonisolated static func quotaWindows(_ state: AccountUsageState?, now: Date = Date()) -> [QuotaWindow] {
        let windows: [UsageWindow] = switch state {
        case let .fresh(snapshot)?: snapshot.quotaWindows(at: now)
        case let .stale(snapshot)?: snapshot.quotaWindows(at: now).filter { $0.resetsAt != nil }
        default: []
        }
        return windows.map {
            QuotaWindow(
                remainingPercent: $0.remainingPercent, resetsAt: $0.resetsAt, durationMinutes: $0.durationMinutes,
            )
        }
    }

    /// Claude's five-hour window, week and each model's own week, while they apply: a window whose
    /// reset has passed is left out until Claude reports again (`CockpitQuota.claudeRemaining`).
    nonisolated static func quotaWindows(_ usage: ClaudeUsageSnapshot?, now: Date) -> [QuotaWindow] {
        guard let usage else { return [] }
        func window(_ window: ClaudeUsageSnapshot.Window?, minutes: Int, model: String? = nil) -> QuotaWindow? {
            guard let window, window.applies(at: now) else { return nil }
            return QuotaWindow(
                remainingPercent: window.remainingPercent, resetsAt: window.resetsAt, durationMinutes: minutes,
                model: model,
            )
        }
        let weeks = usage.modelWeeks.sorted { $0.key < $1.key }.compactMap { name, week in
            window(week, minutes: 10080, model: name)
        }
        return [window(usage.fiveHour, minutes: 300), window(usage.sevenDay, minutes: 10080)].compactMap(\.self)
            + weeks
    }
}
