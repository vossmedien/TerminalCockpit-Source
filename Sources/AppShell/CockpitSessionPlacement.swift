import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    @discardableResult
    func place(
        _ launch: CodexSessionLaunch,
        from current: WorkspaceSession,
        placement: PendingSessionOpen.Placement,
        focuses: Bool = true,
        handoffOrigin: PersistedHandoffOrigin? = nil,
        prepareForPersistence: ((WorkspaceSession) -> Void)? = nil,
        reservedSessionID: SessionID? = nil,
        authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        historyAccountID: AccountID? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws -> SessionID {
        let previousTiles = workspaceTiles
        let created = try await install(
            launch, basedOn: current, handoffOrigin: handoffOrigin, reservedSessionID: reservedSessionID,
            authorizeLaunch: authorizeLaunch,
            historyAccountID: historyAccountID,
            authorizeAsyncLaunch: authorizeAsyncLaunch,
        )
        workspaceSessions.append(created)
        switch placement {
        case .currentTile:
            workspaceTiles.show(created, replacing: current)
        case .newTile:
            workspaceTiles.addVisible(created)
        }
        prepareForPersistence?(created)
        guard await persistSessionsAndTiles() else {
            workspaceTiles = previousTiles
            workspaceSessions.removeAll { $0.id == created.id }
            await runtimeStore.runtime(for: created.id)?.shutdown()
            runtimeStore.remove(created.id)
            windowRegistry.release(created.id, for: currentWindowID)
            throw SessionCommandUIError.persistenceUnavailable
        }
        if case .newTile = placement {
            SessionGridCreationArrangement.shared.created(created, previousTiles: previousTiles)
        }
        if focuses {
            focus(created)
        }
        await assignWorkspaceSessions()
        return created.id
    }

    func install(
        _ launch: CodexSessionLaunch,
        basedOn current: WorkspaceSession,
        handoffOrigin: PersistedHandoffOrigin? = nil,
        reservedSessionID: SessionID? = nil,
        authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        historyAccountID: AccountID? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws -> WorkspaceSession {
        let created = current.replacing(
            with: launch,
            id: reservedSessionID ?? SessionID(),
            project: project(for: launch.workingDirectory),
            handoffOrigin: handoffOrigin,
            historyAccountID: historyAccountID,
        )
        guard windowRegistry.claim(created.id, for: currentWindowID) else {
            throw SessionCommandUIError.sessionOwnedByAnotherWindow
        }
        guard let runtime = runtimeStore.add(created) else {
            windowRegistry.release(created.id, for: currentWindowID)
            throw SessionCommandUIError.runtimeUnavailable
        }
        do {
            try await runtime.replaceDescriptor(
                created, configuration: launch.plan.configuration,
                stillWanted: { _ in Self.launchStillWanted(authorizeLaunch, kind: "codex") },
                authorizeLaunch: authorizeAsyncLaunch,
            )
            return created
        } catch {
            runtimeStore.remove(created.id)
            windowRegistry.release(created.id, for: currentWindowID)
            throw error
        }
    }

    func project(for workingDirectory: URL) -> PersistedProject? {
        CockpitWorktrees.project(containing: workingDirectory, projects: projectController.projects)
    }

    /// The project of a start folder chosen for a new session. The chats container is none: a folder
    /// under it belongs to one chat, and a new chat gets a folder of its own (ADR 0026).
    func sessionProject(for workingDirectory: URL) -> PersistedProject? {
        project(for: workingDirectory).flatMap { $0.id == projectController.chatContainer?.id ? nil : $0 }
    }

    /// A chat keeps its container's permissions even with full access by default: the sandbox is what
    /// keeps it out of the projects; the user can still raise them for one chat (ADR 0026).
    func projectDefaultPermissions(for projectID: ProjectID) -> SessionPermissionConfiguration {
        // Chats follow the user's default like every tile; with the stricter container default a
        // research chat asked for every command (30.09.2026). The rules file keeps projects read-only.
        if defaultsToFullAccess {
            return .fullAccessNoApproval
        }
        if let container = projectController.chatContainer, container.id == projectID {
            return container.defaultPermissions
        }
        return projectController.projects.first(where: { $0.id == projectID })?.defaultPermissions ?? .safeDefault
    }
}
