import AccountFeature
import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import CoreDomain
import Foundation
import ModelFeature
import PersistenceAPI
import SessionFeature
import UsageFeature

public actor LiveAccountRuntimeManager: AccountRuntimeManaging, ModelRuntimeManaging, UsageRuntimeManaging {
    let registry: AccountProfileRegistry
    var executableURL: URL
    private let catalog: SessionCatalog
    let commands: SessionCommandCoordinator
    var profiles: [AccountID: ManagedAccountProfile] = [:]
    var sources: [AccountID: AppServerSessionSource] = [:]
    var historySources: [NativeHistorySourceKey: AppServerSessionSource] = [:]
    var accountClients: [AccountID: any CodexAccountAuthenticating] = [:]
    var systemCheckFlights: [AccountID: AccountSystemCheckFlight] = [:]
    var systemCheckBlockedAccountIDs: Set<AccountID> = []
    var modelCatalogCache: [AccountID: ModelCatalogSnapshot] = [:]
    let usageEngine = UsageEngine()

    public init(
        persistence: any AppPersistence,
        accountsRoot: URL,
        executableURL: URL,
        catalog: SessionCatalog,
        commands: SessionCommandCoordinator,
    ) {
        registry = AccountProfileRegistry(persistence: persistence, accountsRoot: accountsRoot)
        self.executableURL = executableURL
        self.catalog = catalog
        self.commands = commands
    }

    public func bootstrap() async {
        guard profiles.isEmpty else { return }
        guard let stored = try? await registry.profiles() else { return }
        for profile in stored {
            await attach(profile)
        }
        await bindHistoryCommanders()
        await publishRuntimes()
        await refreshAllStatuses()
    }

    public func accounts() -> [ManagedAccountProfile] {
        profiles.values.sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
    }

    public func addAccount(alias: String) async throws -> ManagedAccountProfile {
        let stored = try await registry.add(alias: alias)
        await attach(stored)
        await publishRuntimes()
        guard let result = profiles[stored.id] else { throw LiveAccountRuntimeError.profileUnavailable }
        return result
    }

    public func connectExistingLocalAccount(alias: String) async throws -> ManagedAccountProfile {
        let stored = try await registry.connectExistingLocal(alias: alias)
        await attach(stored)
        await publishRuntimes()
        _ = await refreshStatus(id: stored.id)
        guard let result = profiles[stored.id] else { throw LiveAccountRuntimeError.profileUnavailable }
        return result
    }

    public func renameAccount(id: AccountID, alias: String) async throws {
        let stored = try await registry.rename(id: id, alias: alias)
        guard var profile = profiles[id] else { throw LiveAccountRuntimeError.profileUnavailable }
        profile.alias = stored.alias
        profiles[id] = profile
        await rebuildSource(for: stored)
        await publishRuntimes()
    }

    public func setWorkReserve(id: AccountID, remainingPercent: Int?) async throws {
        guard var profile = profiles[id] else { throw LiveAccountRuntimeError.profileUnavailable }
        let stored = try await registry.setWorkReserve(id: id, remainingPercent: remainingPercent)
        profile.workReservePercent = stored.workReservePercent
        profiles[id] = profile
    }

    public func addDeepSeekAccount(alias: String, apiKey: String) async throws -> ManagedAccountProfile {
        guard let helper = Bundle.main.executableURL else { throw CodexProviderSetupError.helperUnavailable }
        let stored = try await registry.add(alias: alias, usageProvider: .deepseek)
        let location = await registry.location(for: stored)
        do {
            try CodexDeepSeekProfileSetup.configure(
                runtimeProfile(for: location), profileID: stored.id.rawValue, credentialExecutable: helper,
            )
            try CodexProviderCredential.create(apiKey, profileID: stored.id.rawValue)
        } catch {
            try await registry.remove(id: stored.id)
            throw error
        }
        await attach(stored)
        await publishRuntimes()
        _ = await refreshStatus(id: stored.id)
        guard let result = profiles[stored.id] else { throw LiveAccountRuntimeError.profileUnavailable }
        return result
    }

    public func refreshStatus(id: AccountID) async -> CodexAccountStatus {
        guard profiles[id] != nil else {
            return .unavailable(message: String(localized: "Das Accountprofil ist nicht verfügbar.", bundle: .main))
        }
        let status = await authenticator(for: id).status(refreshToken: true)
        updateStatus(status, for: id)
        return status
    }

    /// Also allowed for the existing local home after the user confirmed it in the UI: it lets
    /// the local CLI threads continue under another subscription. Logout stays external.
    public func startBrowserLogin(id: AccountID) async throws -> CodexAccountLoginChallenge {
        guard profiles[id] != nil else { throw LiveAccountRuntimeError.profileUnavailable }
        return try await authenticator(for: id).startBrowserLogin()
    }

    public func startDeviceCodeLogin(id: AccountID) async throws -> CodexAccountLoginChallenge {
        guard profiles[id] != nil else { throw LiveAccountRuntimeError.profileUnavailable }
        return try await authenticator(for: id).startDeviceCodeLogin()
    }

    public func waitForLogin(id: AccountID, loginID: String) async -> CodexAccountLoginCompletion {
        let result = await authenticator(for: id).waitForLogin(loginID: loginID, timeout: .seconds(600))
        if result == .succeeded {
            _ = await refreshStatus(id: id)
        }
        return result
    }

    public func cancelLogin(id: AccountID, loginID: String) async throws {
        try await authenticator(for: id).cancelLogin(loginID: loginID)
    }

    public func logout(id: AccountID) async throws {
        try requireManagedHome(id: id)
        try await authenticator(for: id).logout()
        updateStatus(
            .reauthenticationRequired(message: String(
                localized: "Der Account ist abgemeldet. Bitte erneut anmelden.",
                bundle: .main,
            )),
            for: id,
        )
    }
}

extension LiveAccountRuntimeManager {
    func attach(_ profile: PersistedAccountProfile) async {
        var stored = profile
        let location = await registry.location(for: stored)
        if stored.usageProvider == nil, let helper = Bundle.main.executableURL,
           CodexDeepSeekProfileSetup.isGeneratedProfile(
               runtimeProfile(for: location), profileID: stored.id.rawValue, credentialExecutable: helper,
           ), let identified = try? await registry.identifyUsageProvider(id: stored.id, provider: .deepseek) {
            stored = identified
        }
        let managed = ManagedAccountProfile(
            id: stored.id,
            alias: stored.alias,
            location: location,
            status: .reauthenticationRequired(message: String(
                localized: "Bitte diesen Account anmelden.",
                bundle: .main,
            )),
            usageProvider: stored.usageProvider,
            homeKind: stored.homeKind,
            workReservePercent: stored.workReservePercent,
        )
        profiles[stored.id] = managed
        await rebuildSource(for: stored)
    }

    func rebuildSource(for stored: PersistedAccountProfile) async {
        await stopHistorySources(involving: stored.id)
        await sources[stored.id]?.stop()
        modelCatalogCache[stored.id] = nil
        let location = await registry.location(for: stored)
        let account = CodexAccountDescriptor(id: stored.id, name: stored.alias)
        var profile = runtimeProfile(for: location)
        profile.extraArguments = await commands.cockpitToolArguments(accountID: stored.id)
        let source = AppServerSessionSource(account: account, executableURL: executableURL, profile: profile)
        sources[stored.id] = source
        accountClients[stored.id] = source
    }

    func publishRuntimes() async {
        let ordered = sources.values.sorted { $0.account.name < $1.account.name }
        await catalog.replaceSources(ordered)
        await commands.replaceCommanders(ordered)
        await usageEngine.replaceSources(ordered.map {
            UsageSource(
                account: UsageAccount(id: $0.account.id, alias: $0.account.name),
                reader: usageReader(for: $0),
            )
        })
    }

    func refreshAllStatuses() async {
        await withTaskGroup(of: (AccountID, CodexAccountStatus).self) { group in
            for id in profiles.keys {
                let authenticator = authenticator(for: id)
                group.addTask { await (id, authenticator.status(refreshToken: true)) }
            }
            for await (id, status) in group {
                updateStatus(status, for: id)
            }
        }
    }

    func authenticator(for id: AccountID) -> any CodexAccountAuthenticating {
        if let client = accountClients[id] {
            return client
        }
        let location = profiles[id]?.location ?? AccountProfileLocation(
            root: FileManager.default.temporaryDirectory,
            codexHome: FileManager.default.temporaryDirectory,
            logs: FileManager.default.temporaryDirectory,
        )
        let authenticator = AppServerAccountAuthenticator(
            executableURL: executableURL,
            profile: runtimeProfile(for: location),
        )
        accountClients[id] = authenticator
        return authenticator
    }

    func updateStatus(_ status: CodexAccountStatus, for id: AccountID) {
        guard var profile = profiles[id] else { return }
        profile.status = status
        profiles[id] = profile
    }

    func requireManagedHome(id: AccountID) throws {
        guard let profile = profiles[id] else { throw LiveAccountRuntimeError.profileUnavailable }
        guard profile.homeKind == .isolated else { throw LiveAccountRuntimeError.existingLocalLoginManagedExternally }
    }
}

public enum LiveAccountRuntimeError: LocalizedError, Sendable {
    case profileUnavailable
    case existingLocalLoginManagedExternally

    public var errorDescription: String? {
        switch self {
        case .profileUnavailable: String(localized: "Das Accountprofil ist nicht verfügbar.", bundle: .main)
        case .existingLocalLoginManagedExternally:
            String(
                localized: "Die Anmeldung des lokalen Codex-Homes wird außerhalb von Terminal Cockpit verwaltet.",
                bundle: .main,
            )
        }
    }
}
