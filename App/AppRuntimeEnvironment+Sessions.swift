import AccountRuntimeAdapter
import AppShell
import CockpitInboxFeature
import CodexLaunchAdapter
import CodexRuntime
import CoreDomain
import Foundation
import MemoryFeature
import OrchestrationRuntimeAdapter
import PersistenceAPI
import ProjectFeature
import SessionFeature
import TerminalHostRuntimeAdapter
import TerminalSwiftTermAdapter

extension AppRuntimeEnvironment {
    static func stopRetainedFrontend(key: String) async throws {
        let lookup: @Sendable () async throws -> Int32? = {
            try await Task.detached { try HostSessionLookup.processIdentifier(for: key) }.value
        }
        // The host lists an ended frontend until its next reap; only a confirmed exit waits for that.
        let released: @Sendable () async throws -> Bool = {
            try await HostExitSettling.isReleased(lookup: lookup)
        }
        guard let pid = try await lookup() else { return }
        guard let revision = await NativeProcessRevision.capture(processIdentifier: pid) else {
            guard try await released() else {
                return try await stopChildWithoutExecutablePath(key: key, pid: pid, lookup: lookup)
            }
            return
        }
        guard await NativeProcessTermination.stop(
            processIdentifier: pid, expectedRevision: revision, authorize: { try await lookup() == pid },
        ), try await released() else { throw CodexManagedServerError.unavailable }
    }

    private static func stopChildWithoutExecutablePath(
        key: String, pid: Int32, lookup: @escaping @Sendable () async throws -> Int32?,
    ) async throws {
        guard let host = TerminalHostClient.bundled() else { throw CodexManagedServerError.unavailable }
        let stopped = try await NativeProcessTermination.stopHostChild(pid, lookup: lookup) { signal in
            try await Task.detached { try host.signal(key: key, signal, process: pid) }.value
        }
        guard stopped else { throw CodexManagedServerError.unavailable }
    }

    static func makeSessionServices(
        root: URL,
        persistence: any AppPersistence,
    ) async -> SessionServices? {
        guard ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_DISABLE_SESSION_CATALOG"] != "1",
              let executable = try? CodexExecutableLocator().locate(
                  environment: ProcessInfo.processInfo.environment,
              ).url
        else { return nil }
        let catalog = SessionCatalog(sources: [])
        let commands = SessionCommandCoordinator(
            commanders: [],
            launchPlanner: CodexLaunchPlanner(),
            memoryConfigurator: MemoryLaunchConfigurator(
                serverExecutableURL: memoryServerURL(), delegationInbox: DelegationInbox.standard.directory,
            ),
        )
        let manager = LiveAccountRuntimeManager(
            persistence: persistence,
            accountsRoot: root.appending(path: "Accounts", directoryHint: .isDirectory),
            executableURL: executable,
            catalog: catalog,
            commands: commands,
        )
        let orchestration = makeOrchestrationRuntime(
            root: root, manager: manager, executable: executable, persistence: persistence,
        )
        await bindNativeWorkProvider(commands: commands, manager: manager, orchestration: orchestration)
        let summaries = NativeSessionSummaryGenerator(
            directory: root.appending(path: "Session Summaries"),
            profiles: { accountID in
                try await runtimeProfile(for: accountID, manager: manager, executable: executable)
            },
        )
        return SessionServices(
            catalog: catalog, commands: commands, manager: manager, orchestration: orchestration, summaries: summaries,
        )
    }

    private static func bindNativeWorkProvider(
        commands: SessionCommandCoordinator,
        manager: LiveAccountRuntimeManager,
        orchestration: IsolatedOrchestrationRuntime,
    ) async {
        await commands.setNativeWorkProvider { [weak manager, weak orchestration] account, history, thread, session in
            guard let manager, let orchestration,
                  let original = try await orchestration.existingNativeWorkConnection(
                      accountID: account, historyAccountID: history, threadID: thread, sessionID: session,
                  ), let source = try await manager.existingNativeWorkSource(
                      accountID: account, historyAccountID: history,
                  ) else { return nil }
            return .init(
                sessionID: original.sessionID, accountID: account, historyAccountID: history, threadID: thread,
                runtimeIdentifier: original.runtimeIdentifier, validateBinding: original.validateBinding,
                readSnapshot: {
                    try await source.nativeWorkSnapshot(
                        accountID: account, historyAccountID: history, threadID: thread,
                        connection: original.client, runtimeIdentifier: original.runtimeIdentifier,
                        validateBinding: original.validateBinding,
                    )
                },
            )
        }
    }

    private static func makeOrchestrationRuntime(
        root: URL, manager: LiveAccountRuntimeManager, executable: URL, persistence: any AppPersistence,
    ) -> IsolatedOrchestrationRuntime {
        IsolatedOrchestrationRuntime(
            neutralDirectory: root.appending(path: "Orchestration/Context", directoryHint: .isDirectory),
            persistentServerHost: persistentServerHost(),
            persistNewSessionServer: { CockpitPersistentTerminals.isEnabled },
            profileProvider: { accountID in
                try await runtimeProfile(for: accountID, manager: manager, executable: executable)
            },
            historyProfileProvider: { accountID, historyID in
                let binding = try await manager.orchestrationBinding(for: accountID, historyAccountID: historyID)
                return CodexOrchestrationProfile(
                    accountID: accountID, executableURL: executable, profile: binding.profile,
                    expectedProviderAccountID: binding.providerAccountID,
                )
            },
            claudeConfiguration: { try await ClaudeCoordinatorAccount.configurationDirectory() },
            claudeReadAccess: { await coordinatorReadAccess(persistence) },
            openCodeHome: { OpenCodeCoordinatorProfile.home() },
        )
    }

    /// The coordinator reads every registered project and the iPhone pictures (24.10.2026).
    private static func coordinatorReadAccess(_ persistence: any AppPersistence) async -> ClaudeCoordinatorReadAccess {
        let projects = await (try? persistence.loadWorkspace().projects) ?? []
        return ClaudeCoordinatorReadAccess(
            pictures: CockpitCompanionPictures.directory,
            projects: projects.filter { $0.kind == .project }.map {
                .init(name: $0.name, directory: URL(fileURLWithPath: $0.canonicalPath, isDirectory: true))
            },
        )
    }

    private static func runtimeProfile(
        for accountID: AccountID, manager: LiveAccountRuntimeManager, executable: URL,
    ) async throws -> CodexOrchestrationProfile {
        let binding = try await manager.orchestrationBinding(for: accountID)
        return CodexOrchestrationProfile(
            accountID: accountID, executableURL: executable, profile: binding.profile,
            expectedProviderAccountID: binding.providerAccountID,
        )
    }

    private static func memoryServerURL() -> URL? {
        if let explicit = ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_MEMORY_SERVER_PATH"],
           !explicit.isEmpty {
            return URL(fileURLWithPath: explicit)
        }
        let bundled = Bundle.main.bundleURL
            .appending(path: "Contents/Helpers/TerminalCockpitMemoryServer")
        return FileManager.default.isExecutableFile(atPath: bundled.path) ? bundled : nil
    }

    private static func persistentServerHost() -> CodexServerProcessHost? {
        guard let client = TerminalHostClient.bundled() else { return nil }
        return CodexServerProcessHost(
            lookup: { key in try HostSessionLookup.processIdentifier(for: key, paths: client.paths) },
            attach: { key, pid in try hostLease(client: client, key: key, pid: pid, reattached: true) },
            launch: { request in
                let result = try client.open(
                    key: request.key, executable: request.executable.path, arguments: request.arguments,
                    environment: request.environment.map { "\($0.key)=\($0.value)" },
                    directory: request.directory.path, size: (120, 40), orphanGrace: request.orphanGrace,
                )
                return try hostLease(
                    client: client, key: request.key, pid: result.processIdentifier, reattached: result.reattached,
                )
            },
        )
    }

    private static func hostLease(
        client: TerminalHostClient, key: String, pid: Int32, reattached: Bool,
    ) throws -> CodexServerProcessLease {
        let subscription = try HostOutputSubscription.connect(paths: client.paths, key: key, processIdentifier: pid)
        return CodexServerProcessLease(
            processIdentifier: pid, reattached: reattached, output: subscription.output,
            detach: { subscription.detach() },
        )
    }
}
