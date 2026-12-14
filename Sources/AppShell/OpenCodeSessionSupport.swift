import AccountRuntimeAdapter
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OpenCodeAdapter
import PersistenceAPI
import ProjectFeature
import TerminalAPI

/// OpenCode sessions run the `opencode` CLI with free OpenCode Zen models only, for worker tasks in
/// projects outside the customer group (ADR 0039). Every OpenCode account is one the user added;
/// its home under `Accounts/<id>/OpenCodeHome` keeps config, login, sessions and cache away from `~`
/// (Nachtrag 3.11.2026: no built-in account any more).
enum OpenCodeSessionSupport {
    /// The account earlier builds injected; still an OpenCode account for its tiles and receipts.
    static let legacyAccountID = OpenCodeAccountStore.legacyAccountID

    /// The display name of an OpenCode account that is not (or no longer) listed.
    static let accountName = OpenCodeAccountStore.legacyAccountAlias
    /// The name earlier builds stored; still recognised so old receipts and tiles keep resolving.
    static let legacyAccountName = OpenCodeAccountStore.legacyFixedAlias

    /// Whether an account belongs to OpenCode. Every former comparison against one fixed ID asks
    /// this, so each added account takes the same paths (ADR 0039, Nachtrag 2.11.2026).
    static func isOpenCodeAccount(_ id: AccountID, defaults: UserDefaults = .cockpit) -> Bool {
        OpenCodeAccountStore.isOpenCodeAccount(id, defaults: defaults)
    }

    /// The accounts the Cockpit may run OpenCode work on, in the user's order: every listed account
    /// whose own home carries a usable CLI login. No account is exempt, so a start never lands on a
    /// profile the user did not sign in (Nachtrag 3.11.2026). Reads each home's login database:
    /// call it off the main actor where a view is waiting. `hasLogin` is injectable for tests.
    static func configuredAccountIDs(
        defaults: UserDefaults = .cockpit,
        hasLogin: (URL) -> Bool = { OpenCodeSessionSupport.hasOpenCodeLogin(home: $0) },
    ) -> [AccountID] {
        OpenCodeAccountStore.load(defaults).map(\.id).filter { hasLogin(home(for: $0)) }
    }

    static func alias(of id: AccountID, defaults: UserDefaults = .cockpit) -> String {
        OpenCodeAccountStore.alias(of: id, defaults: defaults) ?? accountName
    }

    /// The switch for OpenCode workers; on again after the review fixes of its launch, plan-first and
    /// restore paths (18.10.2026). Off leaves OpenCode out of the registry and every delegation.
    static let workersEnabled = true
    static let modelPrefix = "opencode/"
    /// Both OpenCode providers the launch accepts: Zen (`opencode/`) and the Go plan (`opencode-go/`).
    static func ownsModelID(_ id: String) -> Bool {
        OpenCodeLiveModelCatalog.supportedPrefixes.contains { id.hasPrefix($0 + "/") }
    }

    /// OpenCode takes no Cockpit effort; the tile records the provider's own default.
    static let effort = "default"
    /// How far back the start observation accepts a session's creation (clock and launch slack).
    static let startWindow: TimeInterval = 300

    /// Fails before any tile exists: never a customer project, only a current free model whose data
    /// policy is recorded. The catalog is the one refreshed at start; an empty one refuses too.
    static func requireWorker(isCustomerProject: Bool, model: String, catalog: [FreeModelCatalogEntry]) throws {
        if isCustomerProject {
            throw WorkerUnavailable(reason: String(
                localized: "Kundenprojekt: keine OpenCode-Worker mit externen Modellen. Nichts gestartet.",
                bundle: .main,
            ))
        }
        if let known = catalog.first(where: { $0.qualifiedID == model }) {
            guard known.dataPolicy != .unknown else {
                throw WorkerUnavailable(reason: String(
                    localized: "Datenschutz-Policy von \(model) ist nicht erfasst; nichts gestartet.", bundle: .main,
                ))
            }
            return
        }
        // Not in the free catalog: an explicitly chosen Go/paid model, which runs on the profile's login.
        guard ownsModelID(model) else {
            let known = catalog.filter { $0.dataPolicy != .unknown }.map(\.qualifiedID).joined(separator: ", ")
            throw WorkerUnavailable(reason: String(
                localized: "\(model) ist kein OpenCode-Modell (\(known)). Nichts gestartet.", bundle: .main,
            ))
        }
    }

    /// Any listed OpenCode account by its UUID or its alias. Nothing else is an OpenCode account.
    static func account(matching reference: String) -> AccountID? {
        OpenCodeAccountStore.account(matching: reference)?.id
    }

    /// The model list of one OpenCode account, read in its own home (review 7, open question 3).
    /// The user's own `~` login never confirms a worker start. One catalog per account is kept, so
    /// repeated pickers reuse the same short-lived list instead of starting the CLI again.
    static func modelCatalog(for account: AccountID) -> OpenCodeLiveModelCatalog {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        if let existing = modelCatalogs[account] {
            return existing
        }
        let created = OpenCodeLiveModelCatalog(
            listing: OpenCodeLiveModelCatalog.live(
                home: home(for: account), configHome: configHome(for: account, tile: nil),
                base: ProcessInfo.processInfo.environment,
            ),
        )
        modelCatalogs[account] = created
        return created
    }

    private static let catalogLock = NSLock()
    private nonisolated(unsafe) static var modelCatalogs: [AccountID: OpenCodeLiveModelCatalog] = [:]

    static var isInstalled: Bool {
        OpenCodeExecutableLocator.locate(environment: ProcessInfo.processInfo.environment) != nil
    }

    static var applicationSupport: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(
            path: "Library/Application Support/Terminal Cockpit", directoryHint: .isDirectory,
        )
    }

    static func home(for account: AccountID) -> URL {
        applicationSupport.appending(
            path: "Accounts/\(account.rawValue.uuidString)/OpenCodeHome", directoryHint: .isDirectory,
        )
    }

    /// The tile's own config root (`XDG_CONFIG_HOME`). OpenCode keeps the managed service port and the
    /// plugin config there, so each tile starts its own server and applies its own inline model,
    /// permissions and MCP environment (review 7, blocker 1). Data and cache stay in the shared
    /// account home: one login, one session store, no copied database.
    static func configHome(for account: AccountID, tile: SessionID?, home: URL? = nil) -> URL {
        let accountHome = home ?? self.home(for: account)
        guard let tile else {
            return accountHome.appending(path: ".config", directoryHint: .isDirectory)
        }
        return accountHome.appending(
            path: "Tiles/\(tile.rawValue.uuidString)/.config", directoryHint: .isDirectory,
        )
    }

    /// An isolated profile is logged into OpenCode when its home holds a usable CLI login. OpenCode 2
    /// keeps that login in its own database (`<home>/.local/share/opencode/opencode.db`), not in the
    /// `auth.json` of line 1, so the existing read-only reader is the one source: it names an active
    /// credential or console account, and an expired or foreign-server token counts as no login
    /// (review W6). Reading the database is a short read-only query, not a login and not a token read.
    static func hasOpenCodeLogin(home: URL) -> Bool {
        OpenCodeUsageReader.hasActiveCredential(home: home)
    }

    /// What another provider continues an OpenCode tile from: OpenCode's own goal while it can still
    /// be pursued, and the tile's open plan. OpenCode has no Codex thread, so no history is imported.
    /// Reads a file: called off the main actor. The home and goal file belong to the tile's account
    /// and have no default, so a handoff of account B never reads another account's profile.
    static func handoffContext(
        threadID: String?, plan: String?, home: URL, statePath: URL?,
    ) -> CodexHandoffContext {
        let goal = threadID.flatMap { readGoal(home: home, sessionID: $0, statePath: statePath) }
            .flatMap { ["active", "paused", "budgetLimited", "usageLimited"].contains($0.status) ? $0 : nil }
        return .init(
            visibleHistory: [], goal: goal?.objective.trimmingCharacters(in: .whitespacesAndNewlines), lastPlan: plan,
        )
    }

    /// Where a tile's handoff reads its goal: the tile's account home and its own goal file.
    static func handoffLocation(for account: AccountID, tile: SessionID) -> (home: URL, statePath: URL?) {
        (home(for: account), goalStatePath(for: account, tile: tile))
    }

    /// The new thread's first turn: always present, even without goal or open plan.
    static func handoffContinuation(_ context: CodexHandoffContext) -> String {
        let parts = [context.goal.map { "Ziel: \($0)" }, context.lastPlan.map { "Offener Plan:\n\($0)" }]
        return (["Setze die aus OpenCode übergebene Arbeit fort."] + parts.compactMap(\.self)).joined(separator: "\n\n")
    }

    /// A tile's or worker's launch: Cockpit MCP tools, user git identity, isolated account home.
    /// `account` is the tile's own OpenCode account (no default).
    static func launchConfiguration(
        _ mode: OpenCodeLaunchMode, directory: URL, model: String?, tileID: SessionID?,
        environment: [String: String], writesServiceDigest: Bool = false, home: URL? = nil,
        account: AccountID, placesWorker: Bool = false, startsInPlan: Bool = false,
    ) async throws -> TerminalLaunchConfiguration {
        try await Task.detached(priority: .userInitiated) {
            try OpenCodePlanStartLocal.$startsInPlan.withValue(startsInPlan) {
                try preparedConfiguration(
                    mode, directory: directory, model: model, tileID: tileID, environment: environment,
                    writesServiceDigest: writesServiceDigest, home: home, account: account, placesWorker: placesWorker,
                )
            }
        }.value
    }

    static func preparedHome(for account: AccountID, override: URL?) throws -> URL {
        let home = launchHome(for: account, override: override)
        if OpenCodeAccountStore.isOpenCodeAccount(account) {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        } else {
            // This check precedes the executable lookup so a removed account fails closed for its
            // own reason instead of reporting a missing CLI.
            guard FileManager.default.fileExists(atPath: home.path) else {
                throw OpenCodeSessionError.accountRemoved
            }
        }
        return home
    }

    static func launchRequest(
        _ mode: OpenCodeLaunchMode, directory: URL, model: String?, tileID: SessionID?, home: URL,
        configHome: URL, account: AccountID, writesServiceDigest: Bool, startsInPlan: Bool = false,
    ) -> OpenCodeLaunchRequest {
        var request = OpenCodeLaunchRequest(mode: mode, workingDirectory: directory, home: home, model: model)
        request.startsInPlan = startsInPlan || OpenCodePlanStartLocal.startsInPlan
            || CockpitSessionAgentModes.storedMode(for: tileID) == .plan
        request.writesServiceDigest = writesServiceDigest
        request.provisionsConfiguration = OpenCodeAccountStore.isOpenCodeAccount(account)
        request.configHome = configHome
        request.goalStatePath = goalStatePath(for: account, tile: tileID, home: home)
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/TerminalCockpitMemoryServer")
        if FileManager.default.isExecutableFile(atPath: helper.path) {
            request.tools = OpenCodeCockpitTools(
                helper: helper, inbox: DelegationInbox.standard.directory,
                sessionID: tileID?.rawValue.uuidString, accountID: account.rawValue.uuidString,
            )
        }
        let gitConfiguration = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".gitconfig")
        request.gitConfiguration = FileManager.default.fileExists(atPath: gitConfiguration.path)
            ? gitConfiguration : nil
        return request
    }
}

private enum OpenCodePlanStartLocal {
    @TaskLocal static var startsInPlan = false
}

enum OpenCodeSessionError: LocalizedError {
    case executableMissing
    case accountRemoved

    var errorDescription: String? {
        switch self {
        case .executableMissing:
            String(localized: "OpenCode ist nicht installiert (Befehl „opencode“ nicht gefunden).", bundle: .main)
        case .accountRemoved:
            String(
                localized: "Dieses OpenCode-Konto wurde entfernt; es wird kein Profil dafür angelegt.",
                bundle: .main,
            )
        }
    }
}

/// The OpenCode coordinator's profile: the first signed-in account of the user's list.
public enum OpenCodeCoordinatorProfile {
    public static func accountID() -> AccountID? {
        OpenCodeSessionSupport.configuredAccountIDs().first
    }

    public static func home() -> URL? {
        accountID().map { OpenCodeSessionSupport.home(for: $0) }
    }
}

/// The user's customer-project choice per project; without one the folder or group decides
/// (`CustomerProjectRule`). Customer projects never reach free external models.
enum CockpitCustomerProjects {
    static let key = "cockpit.projects.customer-override"

    static func isCustomer(
        _ project: PersistedProject, settings: OrchestrationSettings? = nil, defaults: UserDefaults = .cockpit,
    ) -> Bool {
        if CustomerProjectRule.isCustomer(
            path: project.canonicalPath, groupName: project.groupName, override: override(project.id, defaults),
        ) {
            return true
        }
        guard let settings else { return false }
        let dataClass = settings.dataClassification(
            projectID: project.id.rawValue.uuidString, name: project.name,
            path: project.canonicalPath, groupName: project.groupName,
        ).dataClass
        return dataClass == .customer || dataClass == .privateData || dataClass == .secret
    }

    static func set(_ isCustomer: Bool, for project: PersistedProject, defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: key) as? [String: Bool] ?? [:]
        let byDefault = CustomerProjectRule.isCustomerByDefault(
            path: project.canonicalPath,
            groupName: project.groupName,
        )
        // Only a choice that differs from the default is stored, so a moved project follows its new place.
        stored[project.id.rawValue.uuidString] = isCustomer == byDefault ? nil : isCustomer
        defaults.set(stored, forKey: key)
    }

    private static func override(_ id: ProjectID, _ defaults: UserDefaults) -> Bool? {
        (defaults.dictionary(forKey: key) as? [String: Bool])?[id.rawValue.uuidString]
    }
}
