import CockpitInboxFeature
import CoreDomain
import Foundation
import MacIntegration
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import SessionFeature

extension CockpitRootView {
    /// Applies the grid's new order of the tiles it shows, and keeps it only when it was saved.
    /// Sizes set right after a reorder belong to the new order; a failed save restores both.
    func reorderSessionTiles(_ order: [SessionID]) {
        let previousTiles = workspaceTiles
        let previousLayouts = visibleTileLayouts
        let previousDestination = destination
        guard workspaceTiles.reorderVisible(order) else { return }
        Task {
            // Runs after the caller's synchronous resize, so these are the move's own sizes.
            let movedLayouts = visibleTileLayouts
            guard await persistSessionsAndTiles() == false else { return }
            workspaceTiles = previousTiles
            if destination == previousDestination {
                // Only sizes this move changed and nothing changed since go back.
                let current = visibleTileLayouts
                setTileLayouts(Dictionary(uniqueKeysWithValues: movedLayouts.compactMap { id, moved in
                    current[id] == moved && previousLayouts[id] != moved ? (id, previousLayouts[id] ?? .standard) : nil
                }))
            }
            showSessionError(SessionCommandUIError.persistenceUnavailable)
        }
    }

    /// Closing a tile ends its session: the process stops, and the session stays in the closed
    /// tiles to be opened again. Nothing keeps running unseen.
    func closeTile(for session: WorkspaceSession, automatic: Bool = false) {
        Task {
            do { try await closeSessionTile(session, automatic: automatic) }
            catch { showSessionError(error) }
        }
    }

    /// The coordinator awaits process termination and persistence instead of acknowledging a queued Task.
    /// A worker's completion is saved first (`reason` names the close in it); a failed save keeps the tile.
    /// Recording may suspend, so a close checks `stillAllowed` (the caller's own guards; for an automatic
    /// close by default stop, focus and selection) again afterwards; a close that does not happen takes its
    /// record back. A stop's close passes its restart lock: a target restarted meanwhile stays (TC#55).
    /// A tile that is no reported worker saves `sessionRecord` instead, when one is given.
    func closeSessionTile(
        _ session: WorkspaceSession, automatic: Bool = false, reason: String? = nil,
        sessionRecord: WorkerCompletionRecord? = nil, stillAllowed: (@MainActor () -> Bool)? = nil,
    ) async throws {
        // A tile's own running delivery is not cut off by an explicit close either (SPAR-AC-9, #159).
        // An automatic close only removes an already reported worker's finished tile.
        if !automatic, let running = runningDeliveryReason(of: session.id, sessionPath: session.path) {
            throw NativeControlError("\(running) Kachel bleibt offen, bis die Auslieferung fertig ist.")
        }
        var rollback = try await recordWorkerCompletion(session, automatic: automatic, reason: reason)
        if rollback == nil, let sessionRecord {
            rollback = try await recordSessionCompletion(sessionRecord)
        }
        // Also without a record: reading a possible worker's receipt suspended as well.
        let allowed = automatic ? stillAllowed ?? { defaultAutomaticCloseAllowed(session) } : stillAllowed
        if let allowed, !allowed() {
            await rollback?()
            throw CancellationError()
        }
        let reported = CockpitWorkerLinks.shared.links[session.id].flatMap { $0.reported ? $0 : nil }
        do {
            try await closeTileAfterRecord(session, automatic: automatic)
        } catch {
            // The record stays when the tile is closed after all, i.e. could not be restored.
            if workspaceTiles.isVisible(session.id) {
                await rollback?()
            }
            throw error
        }
        // TC#352: a reported delegation's allowlist ends with its tile, in any checkout.
        if let reported {
            releaseDelegationAllowlist(
                reported.delegationID, directory: reported.worktree ?? session.path, atReport: false,
            )
        }
    }

    private func defaultAutomaticCloseAllowed(_ session: WorkspaceSession) -> Bool {
        !CockpitGlobalStopPolicy.shared.isStopped && !scopeStopped(session)
            && selectedSessionID != session.id.rawValue && focusedSessionID != session.id.rawValue
    }

    private func closeTileAfterRecord(_ session: WorkspaceSession, automatic: Bool) async throws {
        CockpitSessionReopenControl.openingTargets.removeValue(forKey: session.id)
        let previousClose = CockpitClosedTiles.record(for: session.id)
        CockpitClosedTiles.record(session.id, automatic: automatic)
        let previousTiles = workspaceTiles
        let previousSelection = selectedSessionID
        workspaceTiles.close(session)
        let closingTile = workspaceTiles.tiles.first { $0.sessionID == session.id }
        if selectedSessionID == session.id.rawValue {
            selectedSessionID = nil
        }
        if focusedSessionID == session.id.rawValue {
            dismissFocusedSession()
        }
        do {
            try await stopSessionFrontend(session)
            try await endSessionServerIfPresent(session)
            guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
            if closedTileStillMatchesStoppedSession(closingTile, session: session) {
                CockpitRunningSessionMemory.forgetRestartRecovery(session.id)
            }
        } catch {
            if workspaceTiles.restoreTile(closingTile, from: previousTiles) {
                if selectedSessionID == nil {
                    selectedSessionID = previousSelection
                }
                if let previousClose {
                    CockpitClosedTiles.record(
                        session.id,
                        automatic: previousClose.automatic,
                        at: previousClose.closedAt,
                    )
                } else {
                    CockpitClosedTiles.forget(session.id)
                }
            }
            throw error
        }
    }

    private func closedTileStillMatchesStoppedSession(
        _ closingTile: WorkspaceTilePresentation?, session: WorkspaceSession,
    ) -> Bool {
        guard let closingTile, closingTile.visibility == .closed,
              workspaceTiles.tiles.first(where: { $0.sessionID == session.id }) == closingTile,
              let current = workspaceSessions.first(where: { $0.id == session.id }) else { return false }
        return current.projectID == session.projectID
            && current.accountID == session.accountID
            && current.effectiveHistoryAccountID == session.effectiveHistoryAccountID
            && current.threadID == session.threadID
            && current.path == session.path
            && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true
    }

    func reopenTile(for session: WorkspaceSession) {
        CockpitWorkerReopenProtection.shared.rememberReopen(
            id: session.id, link: CockpitWorkerLinks.shared.links[session.id],
        )
        CockpitClosedTiles.forget(session.id)
        let previousTiles = workspaceTiles
        let previousSelection = selectedSessionID
        workspaceTiles.reopen(session)
        selectedSessionID = session.id.rawValue
        Task {
            if await persistSessionsAndTiles() {
                recentWorkspace.recordManualOpen(.session(session.id))
                return
            }
            workspaceTiles = previousTiles
            selectedSessionID = previousSelection
            showSessionError(SessionCommandUIError.persistenceUnavailable)
        }
    }

    func cleanupClosedTile(_ session: WorkspaceSession) {
        cleanupClosedTiles([session])
    }

    func cleanupClosedTiles(_ sessions: [WorkspaceSession]) {
        cleanupClosedTiles(sessions, announce: true)
    }

    func stopSession(_ session: WorkspaceSession) {
        // A deliberate stop: the limited-goal resume must not reopen it (TC#117).
        CockpitLimitedClaudeGoalResume.recordUserStop(session.id)
        Task {
            do {
                try await stopSessionFrontend(session)
                try await endSessionServerIfPresent(session)
                projectNotice = ProjectNotice(
                    title: String(localized: "Lokaler Prozess beendet", bundle: .main),
                    message: String(
                        localized:
                        "\(session.session) bleibt als Session erhalten und kann später erneut geöffnet werden.",
                        bundle: .main,
                    ),
                )
            } catch {
                showSessionError(error)
            }
        }
    }

    func repairWorkingDirectory(for session: WorkspaceSession) {
        guard let project = projectController.projects.first(where: { $0.id == session.projectID }) else {
            showSessionErrorMessage(String(
                localized: "Das zugehörige Projekt ist nicht mehr registriert.",
                bundle: .main,
            ))
            return
        }
        Task {
            let projectRoot = SessionWorkingDirectoryPath.canonicalURL(project.canonicalPath)
            guard let selected = await ProjectPicker().chooseFolder(
                title: String(localized: "Startverzeichnis für \(session.session) reparieren", bundle: .main),
                initialURL: projectRoot,
            ) else { return }
            let directory = SessionWorkingDirectoryPath.canonical(selected)
            do {
                try await CockpitTypingLock.tryRunForExplicitRestore(session.id, project: session.projectID) {
                    _ = try await repairSessionWorkingDirectory(session, directory: directory.path)
                }
            } catch { showSessionError(error); return }
            projectNotice = ProjectNotice(
                title: String(localized: "Startverzeichnis repariert", bundle: .main),
                message: String(
                    localized: "Die Session wird beim nächsten Öffnen in \(directory.path) wiederhergestellt.",
                    bundle: .main,
                ),
            )
        }
    }

    /// Shared by the picker and direct CLI. Reads suspend; revalidate immediately before mutation.
    func repairSessionWorkingDirectory(
        _ session: WorkspaceSession, directory: String, beforeMutation: () async throws -> Void = {},
    ) async throws -> WorkspaceSession {
        guard let project = projectController.projects.first(where: { $0.id == session.projectID }) else {
            throw NativeControlError("PROJECT_UNAVAILABLE")
        }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let root = SessionWorkingDirectoryPath.canonicalURL(project.canonicalPath)
        let target = SessionWorkingDirectoryPath.canonicalURL(directory)
        let old = session.path; let runtime = runtimeStore.runtime(for: session.id)
        let identity = runtime?.lifecycle.existingProcessIdentity
        let generation = runtime?.lifecycle.userInputGeneration
        let valid = await Task.detached(priority: .utility) {
            SessionDirectoryRepair.validate(old: old, target: target, root: root)
        }.value
        guard valid else { throw NativeControlError("REPAIR_REFUSED: missing directory or foreign repository.") }
        try await beforeMutation()
        guard valid, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              projectController.projects.first(where: { $0.id == session.projectID })?.canonicalPath == project
              .canonicalPath,
              let current = workspaceSessions.first(where: { $0.id == session.id }),
              CockpitSessionReopenControl.sameBinding(session, current),
              runtimeStore.runtime(for: session.id) === runtime,
              runtime?.lifecycle.existingProcessIdentity == identity,
              runtime?.lifecycle.userInputGeneration == generation,
              runtime?.lifecycle.isRunning != true,
              !requiresImportedSessionReview(current),
              !CockpitRestoreInFlight.sessions.contains(session.id) else {
            throw NativeControlError(
                "REPAIR_REFUSED: stale binding, active process, missing directory or foreign repository.",
            )
        }
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: session.projectID)
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        guard SessionDirectoryRepair.unchanged(
            directory, rootPath: project.canonicalPath, target: target, root: root,
        ) else {
            throw NativeControlError("REPAIR_REFUSED: path or process changed before mutation.")
        }
        let repaired = CockpitSessionReopenControl.repaired(current, path: target.path)
        try await persistDirectoryRepair(repaired, previous: current)
        return try confirmedDirectoryRepair(repaired, runtime: runtime, generation: generation)
    }

    func closedTileCleanupNotice(count: Int) -> ProjectNotice {
        ProjectNotice(
            title: String(localized: "Geschlossene Kacheln bereinigt", bundle: .main),
            message: count == 1
                ? String(
                    localized: "1 Kachel wurde lokal entfernt. Codex-Threads bleiben unverändert.",
                    bundle: .main,
                )
                : String(
                    localized:
                    "\(count) Kacheln wurden lokal entfernt. Codex-Threads bleiben unverändert.",
                    bundle: .main,
                ),
        )
    }
}
