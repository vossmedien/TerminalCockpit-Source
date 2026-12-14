import CoreDomain
import Foundation
import Observation
import OpenCodeAdapter
import SwiftUI

/// Uses the existing daily catalog/store and launch profile. Connecting only prepares its home;
/// availability of the CLI/catalog is deliberately separate from a successful worker turn.
@MainActor @Observable
final class OpenCodeAccountController {
    private let account: AccountID
    private let home: URL
    private let catalog: OpenCodeFreeModelCatalog
    private let installed: @Sendable () -> Bool
    private let prepareProfile: @Sendable () async throws -> Void
    private let loadLiveModels: @Sendable (AccountID) async -> [OpenCodeLiveModel]
    private(set) var isInstalled: Bool?
    private(set) var isConnected = false
    private(set) var isWorking = false
    private(set) var models: [FreeModelCatalogEntry] = []
    /// What the installed CLI reports for this account's own home (`opencode models`).
    private(set) var liveModels: [OpenCodeLiveModel] = []
    private(set) var catalogError: String?
    private(set) var notice: String?
    /// The device-login code and address while the CLI waits for the browser approval.
    private(set) var challenge: OpenCodeDeviceChallenge?
    private(set) var isLoggingIn = false
    /// The isolated profile holds a stored OpenCode login (needed for the Go plan's models).
    private(set) var isAuthenticated = false
    private var hasCheckedCatalog = false
    /// The check in flight; a later caller waits for it and then checks again, so a refresh after a
    /// finished login is never swallowed by one that started before the approval.
    @ObservationIgnored private var runningCheck: Task<Void, Never>?

    init(
        account: AccountID,
        home: URL? = nil,
        catalog: OpenCodeFreeModelCatalog = OpenCodeFreeModelCatalog(
            store: OpenCodeSessionSupport.applicationSupport.appending(path: "OpenCodeFreeModels.json"),
        ),
        installed: @escaping @Sendable () -> Bool = { OpenCodeSessionSupport.isInstalled },
        prepareProfile: (@Sendable () async throws -> Void)? = nil,
        liveModels: (@Sendable (AccountID) async -> [OpenCodeLiveModel])? = nil,
    ) {
        self.account = account
        self.home = home ?? OpenCodeSessionSupport.home(for: account)
        self.catalog = catalog
        self.installed = installed
        loadLiveModels = liveModels ?? { account in
            await OpenCodeSessionSupport.modelCatalog(for: account).models()
        }
        self.prepareProfile = prepareProfile ?? {
            // The existing launch planner prepares this account's home, without starting a process.
            _ = try await OpenCodeSessionSupport.launchConfiguration(
                .interactive(prompt: nil), directory: OpenCodeSessionSupport.applicationSupport,
                model: nil, tileID: nil, environment: [:], account: account,
            )
        }
    }

    func connect() async {
        await check(connect: true)
    }

    /// A row with fixed, invented values for SwiftUI previews and lab snapshots; it starts no
    /// process and reads no stored login. The real controller fills the same fields in `check`.
    static func sample(
        accountID: AccountID = AccountID(), alias _: String, installed: Bool = true,
        authenticated: Bool, loggingIn: Bool = false, connected: Bool = true,
        liveModels: [OpenCodeLiveModel] = [], models: [FreeModelCatalogEntry] = [],
    ) -> OpenCodeAccountController {
        let controller = OpenCodeAccountController(
            account: accountID, home: URL(fileURLWithPath: "/tmp/opencode-lab/\(accountID.rawValue.uuidString)"),
            catalog: OpenCodeFreeModelCatalog(store: nil, fetch: { Data() }), installed: { installed },
            prepareProfile: {},
        )
        controller.fillSample(
            authenticated: authenticated, loggingIn: loggingIn, connected: connected,
            liveModels: liveModels, models: models,
        )
        return controller
    }

    private func fillSample(
        authenticated: Bool, loggingIn: Bool, connected: Bool,
        liveModels: [OpenCodeLiveModel], models: [FreeModelCatalogEntry],
    ) {
        isInstalled = true
        isAuthenticated = authenticated
        isLoggingIn = loggingIn
        isConnected = connected
        self.liveModels = liveModels
        self.models = models
        hasCheckedCatalog = true
    }

    /// The device-login code the CLI printed for this account, shown in its own row.
    func acceptChallenge(_ value: OpenCodeDeviceChallenge) {
        challenge = value
        isLoggingIn = true
    }

    /// A login of this account started (`OpenCodeAccountsController.signIn`, the one login path).
    func beginLogin() {
        isLoggingIn = true
        challenge = nil
        notice = nil
    }

    /// The login ended: approved, cancelled or failed. No code or spinner stays behind.
    func finishLogin() {
        isLoggingIn = false
        challenge = nil
    }

    func refresh() async {
        await check(connect: false)
    }

    private func check(connect: Bool) async {
        while let runningCheck {
            await runningCheck.value
        }
        // The task clears itself on the main actor before it completes, so every waiter resumes
        // to a free slot or to a newer check, never to this finished one.
        let task = Task {
            await performCheck(connect: connect)
            runningCheck = nil
        }
        runningCheck = task
        await task.value
    }

    private func performCheck(connect: Bool) async {
        isWorking = true
        defer { isWorking = false }
        notice = nil
        let installed = installed
        isInstalled = await Task.detached(priority: .utility) { installed() }.value
        if connect, isInstalled == true {
            do { try await prepareProfile() }
            catch { notice = error.localizedDescription }
        }
        let home = home
        isConnected = await Task.detached(priority: .utility) {
            WorkspaceRestoreBuilder.directoryExists(home.path, fileManager: .default)
        }.value
        if isInstalled == true,
           let executable = OpenCodeExecutableLocator.locate(environment: ProcessInfo.processInfo.environment) {
            isAuthenticated = await OpenCodeDeviceLogin.isAuthenticated(
                executable: executable, home: home, baseEnvironment: ProcessInfo.processInfo.environment,
            )
        } else {
            isAuthenticated = false
        }
        if isAuthenticated {
            challenge = nil
        }
        let entries = await catalog.models()
        models = FreeWorkerModelChoice.eligible(entries, taskClass: "mechanical", isCustomerProject: false)
        catalogError = await catalog.lastError
        if isInstalled == true {
            liveModels = await loadLiveModels(account)
        } else {
            liveModels = []
        }
        hasCheckedCatalog = true
    }

    var installationDetail: String {
        switch isInstalled {
        case true: String(localized: "OpenCode-CLI installiert · Nutzung wird je Worker geprüft", bundle: .main)
        case false: String(localized: "OpenCode-CLI fehlt · kein Workerstart möglich", bundle: .main)
        case nil: String(localized: "Installation wird geprüft …", bundle: .main)
        }
    }

    var profileDetail: String {
        let state = isConnected ? String(localized: "Isoliertes Profil verbunden", bundle: .main)
            : String(localized: "Isoliertes Profil noch nicht verbunden", bundle: .main)
        return state + " · " + account.rawValue.uuidString
    }

    var authenticationDetail: String {
        if isLoggingIn {
            return String(localized: "Anmeldung im isolierten Profil läuft …", bundle: .main)
        }
        return isAuthenticated
            ? String(localized: "Im isolierten Profil angemeldet (Go- und Zen-Modelle verfügbar).", bundle: .main)
            : String(localized: "Im isolierten Profil nicht angemeldet; nur Gratis-Modelle laufen.", bundle: .main)
    }

    var catalogDetail: String {
        if let catalogError {
            return String(localized: "Katalog nicht aktualisierbar: \(catalogError).", bundle: .main)
                + " " + String(localized: "\(models.count) Modelle aus dem letzten Katalogstand.", bundle: .main)
        }
        guard hasCheckedCatalog else { return String(localized: "Katalog wird geprüft …", bundle: .main) }
        return models.isEmpty
            ? String(localized: "Keine kostenlosen Modelle mit erfasster Datenschutz-Policy verfügbar.", bundle: .main)
            : String(localized: "\(models.count) kostenlose Modelle mit erfasster Datenschutz-Policy.", bundle: .main)
    }
}
