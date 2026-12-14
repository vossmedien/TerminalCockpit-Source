import AntigravityAdapter
import CoreDomain
import Foundation
import Observation

/// Manages Google AI / Antigravity CLI accounts for the account window, model catalog and usage
/// sidebar: both the connected local `~/.gemini` login and optional isolated profiles (ADR 0072).
@MainActor
@Observable
final class AntigravityAccountsController {
    static let shared = AntigravityAccountsController()

    private(set) var accounts: [AntigravityAccount]
    private(set) var authStates: [AccountID: AntigravityAuthState] = [:]
    var notice: String?

    private let defaults: UserDefaults
    private let probe: @Sendable (URL?) async -> AntigravityAuthState
    private let prepareHome: @Sendable (AccountID) async throws -> URL

    init(
        defaults: UserDefaults = .cockpit,
        probe: (@Sendable (URL?) async -> AntigravityAuthState)? = nil,
        prepareHome: (@Sendable (AccountID) async throws -> URL)? = nil,
    ) {
        self.defaults = defaults
        self.probe = probe ?? { home in
            await Task.detached(priority: .utility) {
                AntigravityCLIProbe.readUsage(isolatedHome: home)
            }.value
        }
        self.prepareHome = prepareHome ?? { id in
            try await Task.detached(priority: .userInitiated) {
                let home = AntigravityAccountFolders.homeDirectory(for: id)
                try AntigravityAccountFolders.prepareIsolatedHome(at: home)
                return home
            }.value
        }
        accounts = AntigravityAccountStore.load(defaults)
    }

    func account(_ id: AccountID) -> AntigravityAccount? {
        for account in accounts where account.id == id {
            return account
        }
        return nil
    }

    /// `nil` means the existing local `~/.gemini` login; isolated accounts get their own `HOME`.
    func isolatedHome(for id: AccountID) -> URL? {
        guard id != AntigravityAccountStore.localAccountID else { return nil }
        if let account = account(id), !account.isolated {
            return nil
        }
        return AntigravityAccountFolders.homeDirectory(for: id)
    }

    func refreshStatuses() async {
        for account in accounts {
            await refreshStatus(account.id)
        }
    }

    func refreshStatus(_ id: AccountID) async {
        guard account(id) != nil else { return }
        let state = await probe(isolatedHome(for: id))
        authStates[id] = state
    }

    /// Connects the existing local `~/.gemini` Antigravity login without copying or storing tokens.
    @discardableResult
    func addLocal() async -> Bool {
        let localID = AntigravityAccountStore.localAccountID
        guard account(localID) == nil else {
            await refreshStatus(localID)
            return false
        }
        let account = AntigravityAccount(
            id: localID,
            alias: AntigravityAccountStore.defaultLocalAlias,
            isolated: false,
        )
        accounts.append(account)
        persist()
        await refreshStatus(localID)
        CockpitProviderBudgetRefresh.changed(localID)
        notice = nil
        return true
    }

    /// Adds a new isolated Antigravity profile with its own `HOME` and shared rules/skills links.
    @discardableResult
    func add(alias: String) async -> Bool {
        let trimmed = String(alias.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !trimmed.isEmpty else { return false }
        let account = AntigravityAccount(alias: trimmed, isolated: true)
        do {
            _ = try await prepareHome(account.id)
        } catch {
            notice = String(
                localized: "Der Ordner für das Google-AI-Konto konnte nicht angelegt werden.",
                bundle: .main,
            ) + " " + error.localizedDescription
            return false
        }
        accounts.append(account)
        persist()
        await refreshStatus(account.id)
        CockpitProviderBudgetRefresh.changed(account.id)
        notice = nil
        return true
    }

    func rename(_ id: AccountID, to alias: String) {
        let trimmed = String(alias.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !trimmed.isEmpty, let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].alias = trimmed
        persist()
    }

    @discardableResult
    func setWorkReserve(_ id: AccountID, percent: Int?) -> Bool {
        guard let index = accounts.firstIndex(where: { $0.id == id }),
              percent.map({ (0 ... 100).contains($0) }) ?? true else { return false }
        accounts[index].workReservePercent = percent == 0 ? nil : percent
        persist()
        return true
    }

    /// Removes the list entry only; `~/.gemini` and isolated profile folders stay on disk.
    func remove(_ id: AccountID) {
        accounts.removeAll { $0.id == id }
        authStates[id] = nil
        persist()
        CockpitProviderBudgetRefresh.changed(id)
    }

    private func persist() {
        AntigravityAccountStore.save(accounts, defaults)
    }
}

/// Exposes all configured Antigravity accounts to the app target's usage composition.
public enum AntigravityUsageAccounts {
    public static func entries(defaults: UserDefaults = .cockpit) -> [(id: UUID, alias: String, home: URL?)] {
        AntigravityAccountStore.load(defaults).map { account in
            let home: URL? = account.isolated
                ? AntigravityAccountFolders.homeDirectory(for: account.id)
                : nil
            return (id: account.id.rawValue, alias: account.alias, home: home)
        }
    }
}
