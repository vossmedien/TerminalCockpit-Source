import CodexAPI
import CoreDomain
import Foundation
import MemoryFeature
import ModelFeature
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    func createSession(
        in current: WorkspaceSession,
        workingDirectory path: String,
        accountID: AccountID,
        selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration,
        memory: MemoryPackConfiguration,
        agentMode: NativeAgentMode = .standard,
    ) {
        Task {
            do {
                // A command-palette start is still an effect start: the saving mode checks it like
                // every other new session (review 6, blocker 2 and point 8).
                try await requireStartSpendingAllowed(
                    projectID: current.projectID, provider: spendingProvider(of: current)?.rawValue,
                    model: selection.model, effort: selection.reasoningEffort, account: accountID,
                    delegation: "session:\(UUID().uuidString)",
                )
                let tile = try await launchCodexSession(
                    in: current, workingDirectory: path, accountID: accountID, selection: selection,
                    permissions: permissions, memory: memory,
                )
                CockpitSessionAgentModes.shared.set(agentMode, for: tile)
                if agentMode == .plan {
                    CockpitPlanStart.pendingCodexPlans.insert(tile)
                }
            } catch {
                showSessionError(error)
            }
        }
    }

    /// Starts a Codex session in a new tile and returns the tile; its thread binds once created.
    func launchCodexSession(
        in current: WorkspaceSession, workingDirectory path: String, accountID: AccountID,
        selection: SessionModelSelection, permissions: SessionPermissionConfiguration,
        memory: MemoryPackConfiguration, focuses: Bool = true, reservedSessionID: SessionID? = nil,
        isWorker: Bool = false, authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws -> SessionID {
        let permit = try scopeWorkPermit(reservedSessionID, current.projectID)
        try CockpitAccountWorkReserve.shared.requireWork(accountID)
        _ = try reservedSessionID.map { try claimReservedWorkerID($0) }
        var placed = false
        defer {
            if !placed, let id = reservedSessionID {
                windowRegistry.release(id, for: currentWindowID)
            }
        }
        guard let sessionCommands, let orchestrationConnector else { throw SessionCommandError.accountUnavailable }
        let directory = try await workingDirectory(for: path)
        let authorize = resourceLaunchAuthorization(
            accountID, sessionID: reservedSessionID, projectID: current.projectID, permit: permit,
            additional: authorizeLaunch,
        )
        try authorize()
        let sessionID = reservedSessionID ?? SessionID()
        let manual = focuses && reservedSessionID == nil
        CockpitResourceComposition.shared.manualStarts.formUnion(manual ? [sessionID] : [])
        defer { CockpitResourceComposition.shared.manualStarts.subtract(manual ? [sessionID] : []) }
        let permissions = codexLeadPermissions(sessionID, requested: permissions)
        let connection = try await resourceTerminalConnection(
            connector: orchestrationConnector, accountID: accountID, sessionID: sessionID, projectID: current.projectID,
        )
        let launch = try await sessionCommands.startRemote(
            accountID: accountID, workingDirectory: directory,
            connection: compactingConnection(connection, sessionID: sessionID, isWorker: isWorker),
            model: selection.model, reasoningEffort: selection.reasoningEffort, permissions: permissions,
            memory: memory, role: codexRole(sessionID, directory: directory, isWorker: isWorker),
            authorize: {
                try await authorizeAsyncLaunch?()
                try await authorize()
            },
        )
        let createdSessionID = try await placeNativeSession(
            launch, connection: connection, from: current, focuses: focuses,
            sessionID: sessionID, authorize: authorize, authorizeAsyncLaunch: authorizeAsyncLaunch,
        )
        placed = true
        return createdSessionID
    }

    private func placeNativeSession(
        _ launch: CodexSessionLaunch, connection: OrchestrationTerminalConnection, from current: WorkspaceSession,
        focuses: Bool, sessionID: SessionID, authorize: @escaping @MainActor () throws -> Void,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws -> SessionID {
        let descriptor = current.replacing(with: launch, id: sessionID, historyAccountID: launch.account.id)
        if isProjectLeadTile(sessionID) {
            try await confirmNativeLeadStartup(
                launch, descriptor: descriptor, connection: connection,
                authorize: authorize, authorizeAsyncLaunch: authorizeAsyncLaunch,
            )
            CockpitPersistentTerminals.noteConnection(
                connection, for: descriptor, confirmedPermissions: launch.permissions,
            )
        }
        rememberNativeQuestionConnection(connection, for: descriptor)
        let createdSessionID = try await place(
            launch, from: current, placement: .newTile, focuses: focuses, reservedSessionID: sessionID,
            authorizeLaunch: authorize, historyAccountID: launch.account.id,
            authorizeAsyncLaunch: authorizeAsyncLaunch,
        )
        if let commands = sessionCommands, let created = windowRegistry.hotSession(for: createdSessionID) {
            await observeNativeQuestions(created, commands: commands)
        }
        Task {
            await refreshSessionCatalog()
            await monitorSessionMaterialization(for: launch, sessionID: createdSessionID)
        }
        return createdSessionID
    }

    private func confirmNativeLeadStartup(
        _ launch: CodexSessionLaunch, descriptor: WorkspaceSession, connection: OrchestrationTerminalConnection,
        authorize: @escaping @MainActor () throws -> Void,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws {
        guard let startup = launch.nativeCoordinationStartup, let threadID = launch.threadID,
              startup.matches(
                  accountID: descriptor.accountID, sessionID: descriptor.id, threadID: threadID,
                  workingDirectory: launch.workingDirectory, runtimeIdentifier: connection.runtimeIdentifier,
              ), let orchestrationConnector
        else { throw OrchestrationError.permissionChanged }
        let attached = try await orchestrationConnector.attach(context: .init(
            identity: .init(
                accountID: descriptor.accountID, projectID: descriptor.projectID, sessionID: descriptor.id,
                threadID: threadID, runtimeIdentifier: startup.runtimeIdentifier,
            ),
            title: descriptor.session, workingDirectory: launch.workingDirectory,
            model: launch.model.map { .init(model: $0, reasoningEffort: launch.reasoningEffort) },
            permissions: launch.permissions, backendConfiguration: startup.configuration,
            nativeCoordinationConfiguration: startup.configuration,
        ), authorize: {
            try await authorizeAsyncLaunch?()
            try await authorize()
        })
        try authorize()
        guard attached.identity.runtimeIdentifier == startup.runtimeIdentifier,
              attached.nativeCoordinationConfiguration != nil
        else { throw OrchestrationError.permissionChanged }
    }

    func monitorSessionMaterialization(
        for launch: CodexSessionLaunch,
        sessionID: SessionID,
    ) async {
        guard launch.materialization != nil, let sessionCommands else { return }
        // Abfrageschleife: nur während des Sitzungsstarts (50 ms bis wenige s); der Vorgang begrenzt die Laufzeit, in Ruhe keine Kosten.
        while !Task.isCancelled {
            guard let runtime = runtimeStore.runtime(for: sessionID), runtime.lifecycle.isRunning else { return }
            do {
                let boundThreadIDs = Set(
                    workspaceSessions
                        .filter { $0.accountID == launch.account.id }
                        .compactMap(\.threadID),
                )
                if let created = try await sessionCommands.discoverMaterializedSession(
                    for: launch,
                    excluding: boundThreadIDs,
                ), bindMaterializedSession(created, to: sessionID) {
                    // Only a saved tile survives a restart; until then the brief stays queued.
                    if await persistSessionsAndTiles() {
                        CockpitWorkerLinks.shared.threadBound(sessionID)
                        await reconcileSupervision()
                    }
                    await refreshSessionCatalog()
                    return
                }
            } catch {
                // A transient app-server failure must not terminate the working TUI.
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    @discardableResult
    func bindMaterializedSession(
        _ created: CodexCreatedSession,
        to sessionID: SessionID,
    ) -> Bool {
        guard let existing = windowRegistry.hotSession(for: sessionID),
              existing.threadID == nil,
              let runtime = runtimeStore.runtime(for: sessionID)
        else { return false }
        let threadKey = CodexThreadKey(
            accountID: existing.accountID,
            threadID: created.threadID,
        )
        guard runtimeStore.sessionID(boundTo: threadKey) == nil else { return false }
        let updated = existing.materialized(
            threadID: created.threadID,
            name: created.name,
        )
        runtime.updateDescriptor(updated)
        replaceWorkspaceSession(updated)
        return true
    }
}
