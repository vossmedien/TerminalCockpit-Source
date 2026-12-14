import CoreDomain
import Foundation
import OpenCodeAdapter
import PersistenceAPI
import SessionFeature
import TerminalAPI

/// The one admission rule for every OpenCode worker start (lead, registry, external, orchestrator):
/// an enabled task class, never a customer project, a current free model with a recorded policy.
/// `planFirst` / `agent_mode: "plan"` starts OpenCode's native read-only plan agent (`--agent plan`).
extension OpenCodeSessionSupport {
    static func workerSelection(
        model: String?, taskClass: DelegationTaskClass?, planFirst _: Bool?, isCustomerProject: Bool,
        catalog: [FreeModelCatalogEntry], free: FreeModelCatalogEntry?, goOpen: Bool, account: AccountID,
        defaults: UserDefaults = .cockpit,
    ) throws -> SessionModelSelection {
        // An explicit model (chat, lead or switch) is a manual choice like any other provider's:
        // it only has to be an OpenCode model, and customer projects never admit OpenCode or free models (TC#314).
        if let explicit = model {
            guard OpenCodeSessionSupport.ownsModelID(explicit) else {
                throw WorkerUnavailable(reason: String(
                    localized: "\(explicit) ist kein OpenCode-Modell. Nichts gestartet.",
                    bundle: .main,
                ))
            }
            if isCustomerProject {
                try requireWorker(isCustomerProject: true, model: explicit, catalog: catalog)
            }
            return .init(model: explicit, reasoningEffort: effort)
        }
        try WorkerTaskClassRouting.requireFreeClass(taskClass)
        // User decision 12.11.2026 (TC#73): the Go model on an account with an open allowance first, in
        // every spending mode; the free DeepSeek model only as its substitute, back to Go once the allowance
        // is open again. One provider family, never another provider. TC#50: an account at its free limit
        // never starts the free model.
        let limited = OpenCodeFreeLimitState.isLimited(account: account, defaults: defaults)
        let freeState: OpenCodeTierState = limited ? .limited : (free == nil ? .unavailable : .available)
        guard let route = OpenCodeWorkerRouting.choose(
            go: goOpen ? .available : .limited, free: freeState, freePolicy: free?.dataPolicy,
        ) else {
            throw WorkerUnavailable(reason: String(
                localized: "Weder das Gratis- noch das Go-Modell von OpenCode ist verfügbar. Nichts gestartet.",
                bundle: .main,
            ))
        }
        try requireWorker(isCustomerProject: isCustomerProject, model: route.model, catalog: catalog)
        // The tile and the status show the chosen model and why it runs.
        OpenCodeWorkerRouteNotice.record(route)
        return .init(model: route.model, reasoningEffort: effort)
    }

    /// Restore needs the tile's own conversation: a recorded thread, else one recovered from OpenCode's
    /// session list by the delegated brief. Without either it is refused, never started fresh.
    static func restoredThread(recorded: String?, recovered: String?) throws -> String {
        guard let thread = recorded ?? recovered else {
            throw NativeControlError(String(
                localized: "OpenCode-Sitzung nicht auffindbar; kein frischer Start ohne Auftrag.",
                bundle: .main,
            ))
        }
        return thread
    }
}

extension CockpitRootView {
    func openCodeWorkerSelection(
        model: String?, taskClass: DelegationTaskClass?, planFirst: Bool?, project: PersistedProject,
        account: AccountID,
    ) throws -> SessionModelSelection {
        // Every plan names its account here, also one a quota spread chose: never a second service on it.
        try OpenCodeServicePerAccount.requireFree(account, occupied: openCodeOccupiedAccounts())
        return try OpenCodeSessionSupport.workerSelection(
            model: model, taskClass: taskClass, planFirst: planFirst,
            isCustomerProject: CockpitCustomerProjects.isCustomer(project, settings: orchestration?.state.settings),
            catalog: OpenCodeFreeModels.shared.models,
            free: taskClass.flatMap { OpenCodeFreeModels.shared.freeWorkerModel(for: project, taskClass: $0) },
            goOpen: openCodeGoRouteOpen(account), account: account,
        )
    }

    /// The thread a restored OpenCode tile reopens. A tile whose start observer had not bound its session
    /// before the Cockpit quit is looked up by its worktree and delegated brief, then bound.
    func openCodeRestoreThread(_ session: WorkspaceSession) async throws -> String {
        if let thread = session.threadID {
            return thread
        }
        let record = NativeInstructionJournal.shared.records.values.first {
            $0.receipt.target.sessionID == session.id && $0.receipt.intentID.hasPrefix("worker-handoff:")
        }
        var recovered: String?
        if let record, let lookup = try? await openCodeTileLookup(session) {
            let expected = OpenCodeLaunchPlanner.submittedPrompt(record.text)
            if let identity = await openCodeRestoreIdentity(session, lookup: lookup, expected: expected) {
                await bindOpenCodeIdentity(identity, intentID: record.receipt.intentID, tile: session.id)
                recovered = identity.sessionID
            }
        }
        return try OpenCodeSessionSupport.restoredThread(recorded: nil, recovered: recovered)
    }

    /// The restore lookup reads only through the tile's service if that still runs (it outlives an app
    /// restart). Otherwise it is refused instead of starting one: every new server resumes all suspended
    /// sessions of the account's shared database, foreign tiles' included (F2, 17.11.2026).
    func openCodeRestoreIdentity(
        _ session: WorkspaceSession, lookup: TerminalLaunchConfiguration, expected: String,
    ) async -> OpenCodeSessionIdentity? {
        let identity = await readOpenCodeStore(lookup, priority: .userInitiated) {
            OpenCodeSessionLookup.identity(
                executable: $0.executable, environment: $0.environment,
                directory: $0.workingDirectory, since: .distantPast, expected: expected,
            )
        }
        if identity == nil {
            CockpitOrchestrationLog.logger.notice(
                "opencode restore lookup without result: \(session.id.rawValue.uuidString, privacy: .public)",
            )
        }
        return identity
    }

    /// The tile's own lookup configuration (its config, state and goal homes, locally or routed to its
    /// remote site): the environment whose registry names the tile's own service. `environment` is the
    /// login environment unless a test names one.
    func openCodeTileLookup(
        _ session: WorkspaceSession, environment: [String: String]? = nil,
    ) async throws -> TerminalLaunchConfiguration {
        try await OpenCodeSessionSupport.tileConfiguration(
            tile: session.id, model: session.model, directory: URL(fileURLWithPath: session.path),
            environment: environment ?? OpenCodeTileLookupSeam.environment, home: openCodeHomeOverride,
            account: session.accountID,
        )
    }

    /// The one way a Cockpit read reaches an OpenCode tile's session store (journal, cost, limit, restore).
    /// `lookup` is the tile's own configuration, so the read goes through the tile's own running service.
    /// It never starts one: every new server restarts the running turns of all tiles on the account's
    /// shared database and resumes their suspended sessions in itself (F2, 17.11.2026). Without a running
    /// service the read is skipped and the caller reads on its next pass.
    func readOpenCodeStore<T: Sendable>(
        _ lookup: TerminalLaunchConfiguration, priority: TaskPriority = .utility,
        _ body: @escaping @Sendable (TerminalLaunchConfiguration) -> T?,
    ) async -> T? {
        await Task.detached(priority: priority) {
            OpenCodeServiceCommand.readThroughService(
                executable: lookup.executable, environment: lookup.environment,
                directory: lookup.workingDirectory, mayStartService: false,
            ) { body(lookup) }
        }.value
    }
}

/// Lab seam for `openCodeTileLookup`: the environment (a fake CLI on `PATH`) a test runs the real read
/// paths with, together with `openCodeHomeOverride`. Nil in the app, which uses the login environment.
@MainActor
enum OpenCodeTileLookupSeam {
    static var environment: [String: String]?
}

/// K1 replacement (18.11.2026): at most one OpenCode service per account home. A second service on the
/// account's shared database restarts the running turns of the other tiles and takes over their suspended
/// sessions ("server restarted", "Command cancelled", SENDER_FOREIGN). A new OpenCode start therefore lands
/// only on an account without an open tile whose service runs. The reason is data integrity alone, not a
/// quota: nothing is counted, and a free second account takes the start. Whether a worker goes to light-host or
/// Inhouse is decided only at its launch, after this choice, so tiles count per account on every host.
enum OpenCodeServicePerAccount {
    /// One OpenCode tile as the rule reads it.
    struct Tile: Equatable {
        let id: SessionID
        let account: AccountID
        /// Its runtime runs, or a restore or reopen is bringing it back.
        let serviceRunning: Bool
        let closed: Bool
        /// The worker reported its result (`cockpit_report`).
        let reported: Bool
    }

    /// Accounts with an open tile (not stopped, not closed, not reported) whose service runs.
    static func occupied(_ tiles: [Tile], excluding tile: SessionID? = nil) -> Set<AccountID> {
        Set(tiles.filter { $0.id != tile && $0.serviceRunning && !$0.closed && !$0.reported }.map(\.account))
    }

    static func reason(_ account: AccountID, defaults: UserDefaults = .cockpit) -> String {
        let alias = OpenCodeSessionSupport.alias(of: account, defaults: defaults)
        return String(localized: "OpenCode-Konto \(alias) hat schon einen laufenden Worker", bundle: .main)
            + " " + String(localized: "(Datenintegrität, ein Dienst je Konto). Nichts gestartet.", bundle: .main)
    }

    static func requireFree(
        _ account: AccountID, occupied: Set<AccountID>, defaults: UserDefaults = .cockpit,
    ) throws {
        guard occupied.contains(account) else { return }
        throw WorkerUnavailable(reason: reason(account, defaults: defaults))
    }

    /// The existing choice (`OpenCodeWorkTargets.workerAccount`) with occupied accounts put last: never
    /// first for the Go route, counted as limited for the free one. When that still lands on an occupied
    /// account, a free limited account (not exhausted) is taken as the routing's own fallback would have.
    /// A named account stays exact. Is the chosen account still occupied, the start is refused.
    @MainActor
    static func account(
        explicit: AccountID?, occupied: Set<AccountID>, targets: OpenCodeWorkTargets, limited: Set<String>,
        goOpen: (AccountID) -> Bool, defaults: UserDefaults = .cockpit,
    ) throws -> AccountID {
        let busy = Set(occupied.map(\.rawValue.uuidString))
        let freeGo = { (id: AccountID) in goOpen(id) && !occupied.contains(id) }
        var chosen = try targets.workerAccount(explicit: explicit, limited: limited.union(busy), goOpen: freeGo)
        if explicit == nil, occupied.contains(chosen) {
            chosen = try targets.workerAccount(explicit: nil, limited: busy, goOpen: freeGo)
        }
        try requireFree(chosen, occupied: occupied, defaults: defaults)
        return chosen
    }
}

extension CockpitRootView {
    /// The account an OpenCode worker (or lead) starts in: the one existing choice under the one-service
    /// rule. `excluding` is the tile this start itself becomes or relaunches. For an automatic choice in the
    /// planning of `delegation`, the accounts other plans under way hold count as occupied too, so two
    /// plannings at once never take the same free account (TC#139).
    func openCodeWorkerAccount(
        explicit: AccountID?, excluding tile: SessionID? = nil, delegation: String? = nil,
    ) throws -> AccountID {
        let planned = explicit == nil
            ? delegation.map { own in Set(CockpitWorkerPlans.live().filter { $0.key != own }.values) } ?? []
            : []
        return try OpenCodeServicePerAccount.account(
            explicit: explicit, occupied: openCodeOccupiedAccounts(excluding: tile).union(planned),
            targets: OpenCodeServicePerAccountSeam.targets ?? .shared,
            limited: OpenCodeFreeLimitState.limitedAccounts(), goOpen: { openCodeGoRouteOpen($0) },
        )
    }

    /// Accounts with an open running OpenCode tile or a start in progress (`OpenCodeAccountReservations`);
    /// `excluding` is the caller's own tile, which never occupies its own account.
    func openCodeOccupiedAccounts(excluding tile: SessionID? = nil) -> Set<AccountID> {
        OpenCodeServicePerAccount.occupied(
            OpenCodeServicePerAccountSeam.tiles ?? openCodeServiceTiles(), excluding: tile,
        ).union(OpenCodeAccountReservations.accounts(excluding: tile))
    }

    private func openCodeServiceTiles() -> [OpenCodeServicePerAccount.Tile] {
        OpenCodeServicePerAccount.tiles(
            workspaceSessions,
            running: { runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true },
            reviving: {
                CockpitRestoreInFlight.sessions.contains($0) || CockpitSessionReopenControl.openingTargets[$0] != nil
            },
            visible: { workspaceTiles.isVisible($0) },
            reported: { CockpitWorkerLinks.shared.links[$0]?.reported == true },
        )
    }
}

extension OpenCodeServicePerAccount {
    /// The workspace's OpenCode tiles only: Claude, Codex and DeepSeek tiles run no OpenCode service.
    static func tiles(
        _ sessions: [WorkspaceSession], running: (SessionID) -> Bool, reviving: (SessionID) -> Bool,
        visible: (SessionID) -> Bool, reported: (SessionID) -> Bool,
        isOpenCode: (AccountID) -> Bool = { OpenCodeSessionSupport.isOpenCodeAccount($0) },
    ) -> [Tile] {
        sessions.filter { isOpenCode($0.accountID) }.map { session in
            let back = reviving(session.id)
            return Tile(
                id: session.id, account: session.accountID, serviceRunning: running(session.id) || back,
                closed: !visible(session.id) && !back, reported: reported(session.id),
            )
        }
    }
}

/// Lab seam for `openCodeWorkerAccount`: the tiles and work targets a test runs the real choice and
/// admission with, without replacing the shared targets other suites read. Nil in the app.
@MainActor
enum OpenCodeServicePerAccountSeam {
    static var tiles: [OpenCodeServicePerAccount.Tile]?
    static var targets: OpenCodeWorkTargets?
}
