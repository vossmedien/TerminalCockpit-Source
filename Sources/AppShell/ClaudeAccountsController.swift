import AccountFeature
import AccountRuntimeAdapter
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature

/// Claude Code accounts next to the Codex profiles, with their sign-in state from the CLI.
@MainActor
@Observable
final class ClaudeAccountsController {
    static let shared = ClaudeAccountsController()
    static let storageKey = "cockpit.claude.accounts"
    private static let apiIDsKey = "cockpit.claude.api-account-identities"

    private(set) var accounts: [ClaudeAccount]
    private(set) var statuses: [AccountID: ClaudeAuthStatus] = [:]
    private(set) var unreadable = Set<AccountID>()
    private var recordedLogin: [AccountID: ClaudeLoginState] = [:]
    private(set) var signingIn: AccountID?
    private(set) var apiKeyStates: [AccountID: ClaudeAPIKeyState] = [:]
    private var apiIDs: Set<AccountID>
    let defaults: UserDefaults
    private let credentials: any ClaudeAPICredentials
    private var credentialMutations = Set<AccountID>()
    var notice: String?

    init(defaults: UserDefaults = .cockpit, credentials: any ClaudeAPICredentials = ClaudeAPIKeychain()) {
        self.defaults = defaults
        self.credentials = credentials
        let stored = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([ClaudeAccount].self, from: $0) } ?? []
        // Accounts exist only when the user added them; an earlier installation keeps its local entry once.
        accounts = Self.migrateImplicitLocal(stored, defaults: defaults)
        apiIDs = Set((defaults.stringArray(forKey: Self.apiIDsKey) ?? []).compactMap {
            UUID(uuidString: $0).map { AccountID(rawValue: $0) }
        }).union(stored.filter(\.isAPI).map(\.id))
        if defaults === UserDefaults.cockpit {
            Task { await ClaudeAPISessionSupport.restoreHelpers() }
        }
    }

    /// The stored keys' own online check; absent for injected test credentials.
    var apiKeychain: ClaudeAPIKeychain? {
        credentials as? ClaudeAPIKeychain
    }

    func account(_ id: AccountID) -> ClaudeAccount? {
        // A plain loop: asked per session and status read; a closure pays an executor check per element.
        for account in accounts where account.id == id {
            return account
        }
        return nil
    }

    /// A deleted API identity remains provider-bound; never restore it as Codex or subscription.
    func isAPI(_ id: AccountID) -> Bool {
        apiIDs.contains(id)
    }

    /// A subscription's usable login, an API account's stored key (an API account has no CLI sign-in status,
    /// so a check on that alone passed over every API member of a switch group). Nil while unchecked.
    func isReady(_ id: AccountID) -> Bool? {
        guard let account = account(id) else { return nil }
        return account.isAPI ? apiKeyStates[id].map { $0 == .stored } : loginState(id)?.isUsable
    }

    func requireAPIKey(_ id: AccountID) async throws {
        guard account(id)?.isAPI == true else { throw ClaudeAPICredentialError.missingAccount }
        let credentials = credentials
        let state = try await Task.detached { try credentials.state(accountID: id) }.value
        guard state != .unavailable else { throw ClaudeAPICredentialError.keychainUnavailable }
        guard state == .stored else { throw ClaudeAPICredentialError.missingKey }
    }

    /// Only the local login runs without a directory. Every other ID, also of a removed account,
    /// keeps its own directory, so a stale binding never lands silently in `~/.claude`.
    func configurationDirectory(for id: AccountID) -> URL? {
        guard id != ClaudeSessionSupport.accountID else { return nil }
        return ClaudeAuth.accountsDirectory(accountID: id.rawValue)
    }

    /// One account's sign-in or key state, for its own "Status prüfen".
    func refreshStatus(_ id: AccountID) async {
        guard let account = account(id) else { return }
        if account.isAPI {
            let credentials = credentials
            apiKeyStates[id] = await Task.detached {
                (try? credentials.state(accountID: id)) ?? .unavailable
            }.value
            return
        }
        let directory = configurationDirectory(for: id), environment = await ClaudeSessionSupport.loginEnvironment()
        await record(ClaudeAuth.status(configurationDirectory: directory, environment: environment), for: id)
    }

    /// TC#98: an unreadable read replaces the last one (never an old "signed in"), a changed login the last check.
    func record(_ status: ClaudeAuthStatus?, for id: AccountID) {
        statuses[id] = status
        unreadable = status == nil ? unreadable.union([id]) : unreadable.subtracting([id])
        // Against the state last recorded, so an end that passed between two reads counts as a change too.
        let before = recordedLogin.updateValue(loginState(id) ?? .unreadable, forKey: id)
        if before != recordedLogin[id] {
            AccountFeedback.shared.report(AccountFeedback.accountKey(id), nil)
        }
    }

    /// Adds an isolated account and opens its browser sign-in right away.
    func add(alias: String) async {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = ClaudeAccount(
            id: AccountID(), alias: trimmed.isEmpty ? "Claude" : trimmed, isolated: true,
        )
        let id = account.id.rawValue
        let prepared = await Task.detached {
            guard let directory = try? ClaudeAuth.prepareDirectory(accountID: id) else { return false }
            ClaudeIsolatedConfiguration.prepare(directory)
            return true
        }.value
        guard prepared else {
            notice = String(localized: "Der Ordner für den Claude-Account konnte nicht angelegt werden.", bundle: .main)
            return
        }
        accounts.append(account)
        persist()
        await signIn(account.id)
    }

    func signIn(_ id: AccountID) async {
        guard account(id)?.isAPI != true, !isAPI(id) else { return }
        signingIn = id
        defer { signingIn = nil }
        let environment = await ClaudeSessionSupport.loginEnvironment()
        let succeeded = await ClaudeAuth.login(
            configurationDirectory: configurationDirectory(for: id),
            environment: environment,
        )
        notice = succeeded ? nil : String(localized: "Die Claude-Anmeldung wurde nicht abgeschlossen.", bundle: .main)
        await refreshStatuses()
    }

    func rename(_ id: AccountID, to alias: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }), !alias.isEmpty else { return }
        accounts[index].alias = accounts[index].isAPI && !alias.hasSuffix(" · API-Abrechnung")
            ? alias + " · API-Abrechnung" : alias
        persist()
    }

    /// Also records the local login's reserve; it then joins the stored list like any other account.
    @discardableResult
    func setWorkReserve(_ id: AccountID, percent: Int?) -> Bool {
        guard let index = accounts.firstIndex(where: { $0.id == id }),
              percent.map({ (0 ... 100).contains($0) }) ?? true else { return false }
        accounts[index].workReservePercent = percent == 0 ? nil : percent
        persist()
        return true
    }

    /// Removes the list entry only: an isolated directory stays on disk and `~/.claude` is never touched.
    func remove(_ id: AccountID) {
        guard !isAPI(id) else { return }
        accounts.removeAll { $0.id == id }
        statuses[id] = nil
        unreadable.remove(id)
        persist()
    }

    /// The user chooses to use the existing local Claude Code login (`~/.claude`) like an added account.
    func addLocal() async {
        guard account(ClaudeSessionSupport.accountID) == nil else { return }
        accounts.append(Self.localAccount)
        persist()
        await refreshStatuses()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: Self.storageKey)
        }
        defaults.set(apiIDs.map(\.rawValue.uuidString), forKey: Self.apiIDsKey)
    }
}

extension ClaudeAccountsController {
    func saveAPI(alias: String, key: String, workspaceID: String? = nil, id: AccountID? = nil) async -> Bool {
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              ClaudeAccount.isValidWorkspaceID(workspaceID),
              id.map({ account($0)?.isAPI == true }) ?? true else {
            notice = String(localized: "API-Konto, Name oder Workspace-ID ungültig.", bundle: .main)
            return false
        }
        if key.isEmpty, let id {
            return updateAPI(alias: name, workspaceID: workspaceID, id: id)
        }
        guard !key.isEmpty else {
            notice = String(localized: "API-Schlüssel fehlt", bundle: .main)
            return false
        }
        let displayName = name.hasSuffix(" · API-Abrechnung") ? name : name + " · API-Abrechnung"
        let accountID = id ?? AccountID(), credentials = credentials
        guard beginCredentialMutation(accountID) else { return false }
        defer { credentialMutations.remove(accountID) }
        do {
            try await Task.detached { try credentials.save(key, accountID: accountID) }.value
            storeAPI(accountID, alias: displayName, workspaceID: workspaceID)
            apiIDs.insert(accountID)
            apiKeyStates[accountID] = .stored
            notice = nil
            persist()
            return true
        } catch {
            notice = (error as? ClaudeAPICredentialError)?.errorDescription ?? String(
                localized: """
                Der API-Schlüssel konnte nicht im Schlüsselbund gespeichert werden (\((error as NSError).code)).
                """,
                bundle: .main,
            )
            return false
        }
    }

    private func storeAPI(_ id: AccountID, alias: String, workspaceID: String?) {
        let workspace = workspaceID?.isEmpty == false ? workspaceID : nil
        if let index = accounts.firstIndex(where: { $0.id == id }) {
            accounts[index].alias = alias
            accounts[index].workspaceID = workspace
        } else {
            accounts.append(ClaudeAccount(id: id, alias: alias, isolated: true, apiKey: true, workspaceID: workspace))
        }
    }

    /// Updates only the selected API profile; its stored credential is never queried or changed.
    func updateAPI(alias: String, workspaceID: String?, id: AccountID) -> Bool {
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = accounts.firstIndex(where: { $0.id == id && $0.isAPI }), !name.isEmpty,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              ClaudeAccount.isValidWorkspaceID(workspaceID) else {
            notice = String(localized: "API-Konto, Name oder Workspace-ID ungültig.", bundle: .main)
            return false
        }
        guard beginCredentialMutation(id) else { return false }
        defer { credentialMutations.remove(id) }
        accounts[index].workspaceID = workspaceID?.isEmpty == false ? workspaceID : nil
        rename(id, to: name)
        notice = nil
        return true
    }

    func removeAPIKey(_ id: AccountID, removeAccount: Bool = false) async -> Bool {
        guard account(id)?.isAPI == true else { return false }
        guard beginCredentialMutation(id) else { return false }
        defer { credentialMutations.remove(id) }
        let credentials = credentials
        do {
            try await Task.detached { try credentials.remove(accountID: id) }.value
            apiKeyStates[id] = .missing
            if removeAccount {
                accounts.removeAll { $0.id == id }; persist()
            }
            notice = nil
            return true
        } catch {
            notice = String(
                localized: "Der API-Schlüssel konnte nicht entfernt werden (\((error as NSError).code)).",
                bundle: .main,
            )
            return false
        }
    }

    private func beginCredentialMutation(_ id: AccountID) -> Bool {
        guard credentialMutations.insert(id).inserted else {
            notice = String(localized: "Dieses API-Konto wird gerade geändert. Bitte erneut versuchen.", bundle: .main)
            return false
        }
        return true
    }
}

#if DEBUG
    extension ClaudeAccountsController {
        /// Test seam, DEBUG builds only: an in-memory account, neither persisted nor in the keychain.
        func registerAPIForTesting(_ id: AccountID, alias: String) {
            storeAPI(id, alias: alias, workspaceID: nil); apiIDs.insert(id); apiKeyStates[id] = .stored
        }

        func registerSubscriptionForTesting(_ id: AccountID, alias: String) {
            accounts.removeAll { $0.id == id }
            accounts.append(ClaudeAccount(id: id, alias: alias, isolated: true))
            statuses[id] = .init(loggedIn: true, email: nil, subscriptionType: "max", authMethod: "claude.ai")
        }

        func removeForTesting(_ id: AccountID) {
            accounts.removeAll { $0.id == id }; statuses[id] = nil; apiIDs.remove(id); apiKeyStates[id] = nil
        }
    }
#endif
