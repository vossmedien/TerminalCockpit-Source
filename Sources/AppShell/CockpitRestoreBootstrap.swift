import Foundation
import PersistenceAPI

extension CockpitRootView {
    func applyRestoredLayout(_ restored: CockpitRestoredWorkspace) {
        sidebarMode = SidebarPresentationMode(restored.layout.sidebarMode)
        restoredWindowFrame = frame(restored.layout)
        sessionTileLayouts = Dictionary(
            uniqueKeysWithValues: restored.layout.sessionTileLayouts.map {
                ($0.sessionID.rawValue, SessionTileLayoutPreference($0))
            },
        )
        if let projectID = restored.layout.selectedProjectID,
           restored.workspace.projects.contains(where: { $0.id == projectID }) {
            destination = .project(projectID)
        }
    }

    func buildRestoredWorkspace(_ restored: CockpitRestoredWorkspace) async -> CockpitSessionProjectMoveRestoredBuild? {
        let expected = CockpitSessionProjectMoveRestoreSnapshot.Capture(
            sessions: allWorkspaceSessions, primary: isPrimaryWindow,
            windowID: currentWindowID, primaryWindowID: windowRegistry.registeredWindowIDs.first,
            generation: CockpitSessionProjectMoveControl.generation,
        )
        let accounts = await sessionCommands?.accounts ?? []
        // Claude Code accounts restore like Codex profiles; their names come from the Claude accounts.
        let claudeNames = ClaudeAccountsController.shared.accounts.map { ($0.id, $0.alias) }
        let accountNames = Dictionary(accounts.map { ($0.id, $0.name) } + claudeNames) { first, _ in first }
        let build = await WorkspaceRestoreBuilder.build(
            workspace: restored.workspace,
            accountNames: accountNames,
        )
        return await publishSessionProjectMoveRestoredWorkspace(build, restored: restored, expected: expected)
    }

    func persistSanitizedTilesIfNeeded(
        restored: CockpitRestoredWorkspace,
        build: CockpitSessionProjectMoveRestoredBuild,
    ) async -> Bool? {
        do {
            return try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
                let current = allWorkspaceSessions
                guard sessionProjectMoveRestoreCaptureIsCurrent(build.capture),
                      CockpitSessionProjectMoveRestoreSnapshot.matches(current, build.sessions) else {
                    presentSessionProjectMoveRestoreConflict()
                    return nil
                }
                guard isPrimaryWindow else { return false }
                let sanitizedTiles = workspaceTiles.persisted(using: current)
                let sanitationPlan = WorkspaceTileSanitationPlan(
                    sanitizedTiles: sanitizedTiles,
                    restoredTiles: restored.workspace.tiles,
                    isPrimaryWindow: isPrimaryWindow,
                )
                guard sanitationPlan == .persistFromPrimary else { return false }
                let persisted = await persistenceController.persist(sessions: current, tiles: sanitizedTiles)
                guard sessionProjectMoveRestoreCaptureIsCurrent(build.capture),
                      CockpitSessionProjectMoveRestoreSnapshot.matches(allWorkspaceSessions, current) else {
                    presentSessionProjectMoveRestoreConflict()
                    return nil
                }
                return !persisted
            }
        } catch {
            presentSessionProjectMoveRestoreConflict()
            return nil
        }
    }
}

extension CockpitRootView {
    func frame(_ layout: PersistedWindowLayout) -> CGRect? {
        guard layout.width > 0, layout.height > 0 else { return nil }
        return CGRect(
            x: layout.originX,
            y: layout.originY,
            width: layout.width,
            height: layout.height,
        )
    }
}

extension CockpitRootView {
    func requiresImportedSessionReview(_ session: WorkspaceSession) -> Bool {
        accountController.accounts.contains {
            $0.id == session.accountID && $0.homeKind == .existingLocal
        }
    }
}
