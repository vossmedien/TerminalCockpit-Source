import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import TerminalAPI

/// The tile's own service, goal state and start-time cleanup. Every tile has its own service on its
/// own recorded port and its own goal file; the account config (MCP servers, AGENTS.md, skills) is
/// shared through links. Extracted so the shared support file stays within the size limit.
extension OpenCodeSessionSupport {
    /// Removes a home that an aborted add prepared. Only an `…/<account-uuid>/OpenCodeHome` path of
    /// this very account is touched, and only while the account is not configured; a foreign or
    /// configured path stays untouched.
    static func discardPreparedHome(for account: AccountID, home override: URL? = nil) async {
        let target = (override ?? home(for: account)).standardizedFileURL
        let owner = target.deletingLastPathComponent().lastPathComponent
        guard target.lastPathComponent == "OpenCodeHome",
              owner.caseInsensitiveCompare(account.rawValue.uuidString) == .orderedSame,
              !OpenCodeAccountStore.isOpenCodeAccount(account) else { return }
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: target)
            let parent = target.deletingLastPathComponent()
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: parent.path), entries.isEmpty {
                try? FileManager.default.removeItem(at: parent)
            }
        }.value
    }

    /// Removes orphaned services and tile configs of homes whose account is no longer configured.
    /// Such a home is never created again (D5) and must not keep a service alive after the account
    /// was removed (review 3, D3).
    static func pruneUnconfiguredAccountTiles(
        isLive: @MainActor @Sendable (SessionID) -> Bool,
        environment: [String: String]? = nil, executable: URL?? = nil,
        accountsRoot: URL? = nil,
        configured: Set<AccountID> = Set(OpenCodeAccountStore.load().map(\.id)),
    ) async {
        let root = accountsRoot ?? applicationSupport.appending(path: "Accounts", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where UUID(uuidString: name) != nil {
            let configuredName = configured.contains {
                $0.rawValue.uuidString.caseInsensitiveCompare(name) == .orderedSame
            }
            guard !configuredName else { continue }
            let home = root.appending(path: name).appending(path: "OpenCodeHome", directoryHint: .isDirectory)
            await pruneOrphanedTiles(
                isLive: isLive, accountHome: home, environment: environment, executable: executable,
            )
        }
    }

    /// The home a launch uses: the account's own home unless a test names one explicitly. The account
    /// is the input, so a restore or switch of account B can never resolve to another profile.
    static func launchHome(
        for account: AccountID, override: URL? = nil,
        resolve: @Sendable (AccountID) -> URL = { home(for: $0) },
    ) -> URL {
        override ?? resolve(account)
    }

    /// Creates and provisions an account's isolated home off the main thread. `add` allows the new
    /// account before it is stored; every other caller only reaches an existing account. A removed
    /// account gets no new home: its leftover folder is only read or pruned.
    static func prepareAccountHome(
        for account: AccountID, home override: URL? = nil, allowUnconfigured: Bool = false,
    ) async throws {
        guard allowUnconfigured || OpenCodeAccountStore.isOpenCodeAccount(account) else {
            throw OpenCodeSessionError.accountRemoved
        }
        let home = override ?? home(for: account)
        let configHome = configHome(for: account, tile: nil, home: home)
        try await Task.detached(priority: .userInitiated) {
            guard allowUnconfigured || isOpenCodeAccount(account) else {
                throw OpenCodeSessionError.accountRemoved
            }
            try FileManager.default.createDirectory(
                at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
            )
            try OpenCodeAccountProvisioning.provision(home: home, configHome: configHome)
        }.value
    }

    /// The tile's own goal state file; nil keeps the account home's shared file for a tile-less launch.
    static func goalStatePath(for account: AccountID, tile: SessionID?, home: URL? = nil) -> URL? {
        guard let tile else { return nil }
        return (home ?? OpenCodeSessionSupport.home(for: account)).appending(
            path: "Tiles/\(tile.rawValue.uuidString)/goals.json", directoryHint: .notDirectory,
        )
    }

    /// Called off the main actor by the Goal observer; never creates or updates plugin state.
    static func readGoal(home: URL, sessionID: String, statePath: URL? = nil) -> OpenCodeGoalState? {
        OpenCodeGoalState.read(home: home, sessionID: sessionID, statePath: statePath)
    }

    /// Ends the tile's own managed service: exactly the service recorded in this tile's home, no
    /// pattern over foreign processes. A missing service is no error. The account is required so the
    /// stop of a tile on account B never reaches into another profile.
    static func stopTileService(
        tile: SessionID, model: String? = nil, environment: [String: String]? = nil, home: URL? = nil,
        account: AccountID,
    ) async -> Bool {
        // The start observation ends with its tile (K2): no read or goal command after the stop.
        await OpenCodeStartObservations.cancel(tile)
        let resolvedEnvironment: [String: String] = if let environment {
            environment
        } else {
            await ClaudeSessionSupport.loginEnvironment()
        }
        guard let lookup = try? await launchConfiguration(
            .interactive(prompt: nil), directory: home ?? OpenCodeSessionSupport.home(for: account), model: model,
            tileID: tile,
            environment: resolvedEnvironment, writesServiceDigest: false, home: home, account: account,
        ) else { return false }
        return await Task.detached(priority: .utility) {
            OpenCodeServiceCommand.stop(
                executable: lookup.executable, environment: lookup.environment, directory: lookup.workingDirectory,
            )
        }.value
    }

    /// Ends the background services an earlier run left in this app's own account homes (3.11.2026).
    /// The whole sweep is bounded (`OpenCodeOrphanedServices.timeout`): a hanging `ps`/`lsof` ends at
    /// the deadline and nothing is killed, so the window start can wait for it. Only the primary window
    /// runs it: at start (`OpenCodeStartupOrder`) and in the orphan sweep (`sweepOrphanProcesses`).
    static func reapOrphanedServices(
        accountsRoot: URL? = nil,
        listing: @escaping OpenCodeOrphanedServices.Listing = OpenCodeOrphanedServices.liveListing,
        terminate: @escaping OpenCodeOrphanedServices.Termination = OpenCodeOrphanedServices.terminate,
        timeout: TimeInterval = OpenCodeOrphanedServices.timeout, protectedAccounts: Set<String> = [],
    ) async {
        let root = accountsRoot ?? applicationSupport.appending(path: "Accounts", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let stopped = await Task.detached(priority: .utility) {
            OpenCodeOrphanedServices.reap(
                listing: listing, terminate: terminate, accountsRoot: root, timeout: timeout,
                protectedAccounts: protectedAccounts,
            )
        }.value
        guard !stopped.isEmpty else { return }
        CockpitOrchestrationLog.logger.notice(
            "opencode orphaned services stopped: \(stopped.map(String.init).joined(separator: ","), privacy: .public)",
        )
    }

    /// Removes orphaned services and config homes for every listed account. Tests pass explicit
    /// accounts and homes; production takes the stored list.
    static func pruneOrphanedTiles(
        isLive: @MainActor @Sendable (SessionID) -> Bool,
        environment: [String: String]? = nil, executable: URL?? = nil,
        accounts: [AccountID] = OpenCodeAccountStore.load().map(\.id),
        homes: @escaping @Sendable (AccountID) -> URL = { OpenCodeSessionSupport.home(for: $0) },
    ) async {
        for account in accounts {
            await pruneOrphanedTiles(
                isLive: isLive, accountHome: homes(account), environment: environment, executable: executable,
            )
        }
    }

    /// Removes the services and config homes of tiles that no longer exist in one account home, e.g.
    /// after a crash left a closed tile's service behind (review 8, point 5). Only directories below
    /// that account's own `Tiles` folder are touched.
    static func pruneOrphanedTiles(
        isLive: @MainActor @Sendable (SessionID) -> Bool, accountHome: URL,
        environment: [String: String]? = nil, executable: URL?? = nil,
    ) async {
        let resolvedEnvironment: [String: String] = if let environment {
            environment
        } else {
            await ClaudeSessionSupport.loginEnvironment()
        }
        let accountHome = accountHome
        let tiles = accountHome.appending(path: "Tiles", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tiles.path)) ?? []
        // `executable: .some(nil)` is the lab's "CLI missing"; without the CLI no service can run and
        // no new state can appear, so everything is kept (review 10, blocker 4).
        let resolvedExecutable: URL? = switch executable {
        case let .some(value): value
        case .none: OpenCodeExecutableLocator.locate(environment: resolvedEnvironment)
        }
        guard let executable = resolvedExecutable else { return }
        for name in names {
            guard let uuid = UUID(uuidString: name) else { continue }
            let tileID = SessionID(rawValue: uuid)
            guard await !(MainActor.run { isLive(tileID) }) else { continue }
            let tileHome = tiles.appending(path: name)
            // A goal or a running service proves a live (or paused) session even when the tile is not
            // in this window's list; its `goals.json` is never deleted (review 9, point 8).
            if tileHasGoal(tileHome) {
                continue
            }
            if await removeOrphan(
                name: name, tileID: tileID, tileHome: tileHome, accountHome: accountHome,
                executable: executable, environment: resolvedEnvironment, isLive: isLive,
            ) {
                CockpitOrchestrationLog.logger.notice(
                    "opencode orphan tile service removed: \(name, privacy: .public)",
                )
            }
        }
    }

    /// Probes and removes exactly this one orphan. A running service or a tile that becomes live
    /// again keeps everything; the awaited service stop sits between the last live check and the
    /// removal, and a new tile with the same UUID cannot appear in that window.
    private static func removeOrphan(
        name _: String, tileID: SessionID, tileHome: URL, accountHome: URL, executable: URL,
        environment: [String: String], isLive: @MainActor @Sendable (SessionID) -> Bool,
    ) async -> Bool {
        var request = OpenCodeLaunchRequest(
            mode: .interactive(prompt: nil), workingDirectory: accountHome, home: accountHome, model: nil,
        )
        request.configHome = tileHome.appending(path: ".config", directoryHint: .isDirectory)
        request.stateHome = tileHome.appending(path: "state", directoryHint: .isDirectory)
        let tileEnvironment = OpenCodeLaunchPlanner.environment(request, model: nil, base: environment)
        if await Task.detached(priority: .utility, operation: {
            OpenCodeServiceCommand.isRunning(
                executable: executable, environment: tileEnvironment, directory: accountHome,
            )
        }).value {
            return false
        }
        guard await !(MainActor.run { isLive(tileID) }) else { return false }
        _ = await Task.detached(priority: .utility) {
            OpenCodeServiceCommand.stop(
                executable: executable, environment: tileEnvironment, directory: accountHome,
            )
        }.value
        try? FileManager.default.removeItem(at: tileHome)
        return true
    }

    /// Only a missing file or a surely empty goal map is "no goal". An unreadable, malformed or
    /// unexpected file is kept: in doubt a tile is not deleted (review 10, blocker 4).
    private static func tileHasGoal(_ tileHome: URL) -> Bool {
        let file = tileHome.appending(path: "goals.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        guard let data = try? Data(contentsOf: file),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let goals = object["goals"] as? [String: Any] else { return true }
        return !goals.isEmpty
    }

    /// The exact environment a tile's own server starts with (model, permissions, MCP tools, goal
    /// state). A lookup must use it too: a lookup that starts the service first must not start it
    /// without the tile's config (review 8, blocker 1).
    static func tileConfiguration(
        tile: SessionID, model: String?, directory: URL, environment: [String: String]? = nil, home: URL? = nil,
        account: AccountID,
    ) async throws -> TerminalLaunchConfiguration {
        let resolvedEnvironment: [String: String] = if let environment {
            environment
        } else {
            await ClaudeSessionSupport.loginEnvironment()
        }
        // A lookup/stop never rotates the service: only a real launch writes a new digest.
        return try await launchConfiguration(
            .interactive(prompt: nil), directory: directory, model: model, tileID: tile,
            environment: resolvedEnvironment, writesServiceDigest: false, home: home, account: account,
        )
    }

    /// The tiles whose state home holds a service registry, with that registry's environment (as in
    /// `removeOrphan`). The CLI writes `state/opencode/service.json` when a tile's service starts
    /// (18.11.2026: 10 running services, 14 such files, 133 tile folders); `service status` decides.
    static func startedTileRegistries(
        accountsRoot: URL, environment: [String: String],
    ) -> [OpenCodeRestartInterrupt.Tile] {
        let manager = FileManager.default
        var found: [OpenCodeRestartInterrupt.Tile] = []
        let accounts = (try? manager.contentsOfDirectory(atPath: accountsRoot.path)) ?? []
        for account in accounts where UUID(uuidString: account) != nil {
            let home = accountsRoot.appending(path: "\(account)/OpenCodeHome", directoryHint: .isDirectory)
            let names = (try? manager.contentsOfDirectory(atPath: home.appending(path: "Tiles").path)) ?? []
            for name in names where UUID(uuidString: name) != nil {
                let tileHome = home.appending(path: "Tiles/\(name)", directoryHint: .isDirectory)
                var request = OpenCodeLaunchRequest(
                    mode: .interactive(prompt: nil), workingDirectory: home, home: home, model: nil,
                )
                request.configHome = tileHome.appending(path: ".config", directoryHint: .isDirectory)
                request.stateHome = tileHome.appending(path: "state", directoryHint: .isDirectory)
                guard manager.fileExists(atPath: tileHome.appending(path: "state/opencode/service.json").path)
                else { continue }
                let tileEnvironment = OpenCodeLaunchPlanner.environment(request, model: nil, base: environment)
                found.append(.init(name: name, accountHome: home, environment: tileEnvironment))
            }
        }
        return found
    }
}
