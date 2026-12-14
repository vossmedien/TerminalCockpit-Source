import AppKit
import CoreDomain
import Foundation
import Observation
import OpenCodeAdapter

/// The user-visible OpenCode accounts. The stored list is the one source (`OpenCodeAccountStore`);
/// this controller mirrors it for the account window and runs the native device login per account.
/// Every account keeps its own `Accounts/<id>/OpenCodeHome`, so logins, sessions and caches never
/// mix. Every account is one the user added, renamed and may remove; the CLI's own `~` login is
/// never part of the list (ADR 0039, Nachtrag 3.11.2026).
@MainActor @Observable
final class OpenCodeAccountsController {
    typealias Login = OpenCodeLoginAttempts.Login

    /// The app's list; a finished login refreshes the cached work targets (`OpenCodeWorkTargets`).
    static let shared = OpenCodeAccountsController(changed: { await OpenCodeWorkTargets.shared.refresh() })
    /// How long a device login may wait for the browser approval before it is ended.
    static let loginDeadline: Duration = .seconds(15 * 60)
    private(set) var accounts: [OpenCodeAccountIdentity]
    /// The accounts whose device login runs right now; each runs its own CLI process.
    private(set) var signingIn: Set<AccountID> = []
    var notice: String?
    @ObservationIgnored private var details: [AccountID: OpenCodeAccountController] = [:]
    @ObservationIgnored private let logins: OpenCodeLoginAttempts
    private let defaults: UserDefaults
    private let installed: @Sendable () -> Bool
    private let home: @Sendable (AccountID) -> URL
    private let makeDetail: @MainActor @Sendable (AccountID) -> OpenCodeAccountController
    private let inUse: @MainActor (AccountID) -> Bool
    private let changed: @MainActor () async -> Void

    init(
        defaults: UserDefaults = .cockpit,
        installed: @escaping @Sendable () -> Bool = { OpenCodeSessionSupport.isInstalled },
        home: @escaping @Sendable (AccountID) -> URL = { OpenCodeSessionSupport.home(for: $0) },
        login: Login? = nil,
        open: (@MainActor (URL) -> Void)? = nil,
        deadline: Duration = OpenCodeAccountsController.loginDeadline,
        detail: (@MainActor @Sendable (AccountID) -> OpenCodeAccountController)? = nil,
        inUse: (@MainActor (AccountID) -> Bool)? = nil,
        changed: @escaping @MainActor () async -> Void = {},
    ) {
        self.changed = changed
        self.defaults = defaults
        self.installed = installed
        self.home = home
        let login: Login = login ?? { _, home, challenge in
            guard let executable = OpenCodeExecutableLocator.locate(
                environment: ProcessInfo.processInfo.environment,
            ) else { return false }
            return await OpenCodeDeviceLogin.start(
                executable: executable, home: home, baseEnvironment: ProcessInfo.processInfo.environment,
                challenge: challenge,
            )
        }
        logins = OpenCodeLoginAttempts(
            login: login, open: open ?? { url in NSWorkspace.shared.open(url) }, deadline: deadline,
        )
        makeDetail = detail ?? { account in
            OpenCodeAccountController(account: account, installed: installed)
        }
        self.inUse = inUse ?? { id in
            CockpitUsageBridge.shared.workspaceAccountIDs.contains(id)
                || CockpitUsageBridge.shared.activeAccountIDs.contains(id)
        }
        accounts = OpenCodeAccountStore.load(defaults)
    }

    /// The per-account detail (login state, models, connect); one instance per account.
    func detail(for id: AccountID) -> OpenCodeAccountController {
        if let existing = details[id] {
            return existing
        }
        let created = makeDetail(id)
        details[id] = created
        return created
    }

    func account(_ id: AccountID) -> OpenCodeAccountIdentity? {
        accounts.first { $0.id == id }
    }

    func refresh() async {
        for account in accounts {
            await detail(for: account.id).refresh()
        }
    }

    func refresh(_ id: AccountID) async {
        await detail(for: id).refresh()
    }

    /// Adds an isolated account and starts its login right away, like Claude and Codex accounts.
    /// Returns once the account is listed: the login runs on in its row with code, link and cancel,
    /// so neither the add sheet nor the row's details wait for the browser approval.
    func add(alias: String) async -> Bool {
        let name = Self.normalized(alias)
        guard !name.isEmpty else { return false }
        guard !isAliasTaken(name) else {
            notice = String(localized: "Dieser Kontoname ist bereits vergeben.", bundle: .main)
            return false
        }
        guard installed() else {
            notice = String(
                localized: "OpenCode ist nicht installiert (Befehl „opencode“ nicht gefunden).", bundle: .main,
            )
            return false
        }
        let account = OpenCodeAccountIdentity(alias: name)
        do {
            try await OpenCodeSessionSupport.prepareAccountHome(
                for: account.id, home: home(account.id), allowUnconfigured: true,
            )
        } catch {
            notice = String(localized: "Der Ordner für das OpenCode-Konto konnte nicht angelegt werden.", bundle: .main)
                + " " + error.localizedDescription
            return false
        }
        // The name was checked before the await; a parallel add may have taken it since. The home
        // this add prepared then belongs to no account and is removed again.
        guard !isAliasTaken(name) else {
            await OpenCodeSessionSupport.discardPreparedHome(for: account.id, home: home(account.id))
            notice = String(localized: "Dieser Kontoname ist bereits vergeben.", bundle: .main)
            return false
        }
        accounts.append(account)
        persist()
        notice = String(
            localized: "OpenCode-Konto „\(account.alias)“ wurde isoliert angelegt; die Anmeldung folgt.",
            bundle: .main,
        )
        Task { await signIn(account.id) }
        return true
    }

    @discardableResult
    func rename(_ id: AccountID, to alias: String) -> Bool {
        let name = Self.normalized(alias)
        guard !name.isEmpty, let index = accounts.firstIndex(where: { $0.id == id }) else { return false }
        guard !isAliasTaken(name, excluding: id) else {
            notice = String(localized: "Dieser Kontoname ist bereits vergeben.", bundle: .main)
            return false
        }
        accounts[index].alias = name
        persist()
        notice = String(localized: "OpenCode-Konto wurde umbenannt.", bundle: .main)
        return true
    }

    /// A name identifies an account only for the user, so it must be unique: a control action or a
    /// delegation that names an account would otherwise resolve to the first match. Comparison is
    /// case-insensitive and Unicode-normalized (composed), so `Über` and `U` + combining diaeresis are
    /// the same name. The historical name `OpenCode Free` stays reserved for old receipts.
    func isAliasTaken(_ alias: String, excluding id: AccountID? = nil) -> Bool {
        let name = Self.comparable(alias)
        if name.caseInsensitiveCompare(Self.comparable(OpenCodeAccountStore.legacyFixedAlias)) == .orderedSame {
            return true
        }
        return accounts.contains {
            $0.id != id && Self.comparable($0.alias).caseInsensitiveCompare(name) == .orderedSame
        }
    }

    private static func comparable(_ alias: String) -> String {
        alias.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    @discardableResult
    func setWorkReserve(_ id: AccountID, percent: Int?) -> Bool {
        guard let index = accounts.firstIndex(where: { $0.id == id }),
              percent.map({ (0 ... 100).contains($0) }) ?? true else { return false }
        accounts[index].workReservePercent = percent == 0 ? nil : percent
        persist()
        return true
    }

    /// Removes only the list entry: the isolated home stays on disk, so its sessions and login can
    /// be reached again by adding the same folder later. A running tile keeps its account bound.
    @discardableResult
    func remove(_ id: AccountID) -> Bool {
        guard account(id) != nil else { return false }
        guard !inUse(id) else {
            notice = String(
                localized: "Dieses OpenCode-Konto hat laufende, gespeicherte oder pausierte Kacheln.",
                bundle: .main,
            ) + " " + String(localized: "Bitte zuerst beenden oder schließen, dann entfernen.", bundle: .main)
            return false
        }
        guard !signingIn.contains(id) else {
            notice = String(
                localized: "Die Anmeldung dieses Kontos läuft noch. Bitte warten, bis sie abgeschlossen ist.",
                bundle: .main,
            )
            return false
        }
        accounts.removeAll { $0.id == id }
        details[id] = nil
        persist()
        notice = String(
            localized: "OpenCode-Konto wurde aus der Liste entfernt; der Ordner bleibt auf der Festplatte.",
            bundle: .main,
        )
        return true
    }

    /// The one login path: the CLI's own device login inside this account's home, never a key the
    /// Cockpit stores. The code and link reach this account's row, the approval page opens once in
    /// the default browser, and the row's details fill while the CLI waits for the approval.
    func signIn(_ id: AccountID) async {
        guard account(id) != nil, !signingIn.contains(id), installed() else { return }
        signingIn.insert(id)
        let detail = detail(for: id)
        detail.beginLogin()
        let result = await logins.run(
            id, home: home(id), present: { detail.acceptChallenge($0) }, waiting: { await detail.refresh() },
        )
        signingIn.remove(id)
        detail.finishLogin()
        // The account may have been removed while the login ran; then no detail state is refreshed.
        guard account(id) != nil else { return }
        await detail.refresh()
        await changed()
        notice = OpenCodeLoginAttempts.outcome(result, authenticated: detail.isAuthenticated)
    }

    /// Ends a running login of this account: exactly its own CLI process, no other one.
    func cancelSignIn(_ id: AccountID) {
        logins.cancel(id)
    }

    private func persist() {
        OpenCodeAccountStore.save(accounts, defaults)
    }

    private static func normalized(_ alias: String) -> String {
        let value = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(value.prefix(80))
    }
}

extension OpenCodeAccountsController {
    /// Retires the entry earlier builds injected, once, after the workspace was restored: it stays
    /// only while a tile, the orchestrator, a group or a policy names it (`OpenCodeWorkTargets.references`).
    func retireLegacyAccount(inUse: Set<AccountID>) {
        guard OpenCodeAccountStore.retireLegacyAccount(inUse: inUse, defaults: defaults) else { return }
        accounts = OpenCodeAccountStore.load(defaults)
        details = details.filter { id, _ in accounts.contains { $0.id == id } }
    }

    /// "Profil verbinden": prepares the account's existing home without starting a process.
    func connect(_ id: AccountID) async {
        do {
            try await OpenCodeSessionSupport.prepareAccountHome(for: id, home: home(id))
            await refresh(id)
        } catch {
            notice = error.localizedDescription
        }
    }
}

/// Every listed OpenCode account as a usage source for the app's composition; none without a list entry. The app target
/// depends on AppShell, not on the adapter, so it asks this instead of reading the store itself.
public enum OpenCodeUsageAccounts {
    public static func entries() -> [(id: UUID, alias: String, home: URL)] {
        OpenCodeAccountStore.load().map { account in
            (id: account.id.rawValue, alias: account.alias, home: OpenCodeSessionSupport.home(for: account.id))
        }
    }
}
