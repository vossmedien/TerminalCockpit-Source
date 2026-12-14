import ClaudeCLIAdapter
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Removes closed tiles whose process ended; `announce` is off for the Cockpit's own cleanup
    /// of finished workers, which the user did not ask for. Chats go only by their own "Löschen".
    func cleanupClosedTiles(_ sessions: [WorkspaceSession], announce: Bool) {
        let closedIDs = Set(workspaceTiles.closedSessions(in: allWorkspaceSessions).filter { !isChat($0) }.map(\.id))
        let requestedIDs = Set(sessions.map(\.id))
        let removableIDs = closedIDs.intersection(requestedIDs).filter {
            runtimeStore.runtime(for: $0)?.lifecycle.isRunning != true
        }
        guard !removableIDs.isEmpty else {
            guard announce else { return }
            showSessionErrorMessage(
                String(
                    localized: "Nur geschlossene Kacheln mit beendetem lokalem Prozess können bereinigt werden.",
                    bundle: .main,
                ),
            )
            return
        }

        Task { await removeClosedTiles(removableIDs, announce: announce) }
    }

    /// Ends each target's frontend and session server, then forgets the tiles. Without `announce`
    /// (the Cockpit's own retention) a refusal is only logged: the user asked for nothing.
    func removeClosedTiles(_ removableIDs: Set<SessionID>, announce: Bool) async {
        let targets = allWorkspaceSessions.filter { removableIDs.contains($0.id) }
        let targetTiles = workspaceTiles.tiles.filter { removableIDs.contains($0.sessionID) }
        do {
            // An unbound runtime after app startup says nothing about a retained host process.
            // End the original frontend/backend before forgetting the only local binding.
            for session in targets {
                try requireClosedCleanupTarget(session, tiles: targetTiles)
                try await stopSessionFrontend(session)
                try requireClosedCleanupTarget(session, tiles: targetTiles)
                try await endSessionServerIfPresent(session)
            }
            for session in targets {
                try requireClosedCleanupTarget(session, tiles: targetTiles)
            }
        } catch {
            if announce {
                showSessionError(error)
            } else {
                CockpitOrchestrationLog.logger.notice(
                    "closed tile retention skipped: \(String(describing: error), privacy: .public)",
                )
            }
            return
        }
        await finishClosedTileCleanup(removableIDs, announce: announce)
    }

    private func finishClosedTileCleanup(_ removableIDs: Set<SessionID>, announce: Bool) async {
        let previousHot = workspaceSessions
        let previousArchived = windowRegistry.archivedSessions
        let previousTiles = workspaceTiles
        let previousLayouts = sessionTileLayouts
        windowRegistry.removeSessions { removableIDs.contains($0.id) }
        for sessionID in removableIDs {
            workspaceTiles.remove(sessionID: sessionID)
            sessionTileLayouts.removeValue(forKey: sessionID.rawValue)
        }
        guard await persistSessionsAndTiles() else {
            windowRegistry.restore(hot: previousHot, archived: previousArchived)
            workspaceTiles = previousTiles
            sessionTileLayouts = previousLayouts
            showSessionError(SessionCommandUIError.persistenceUnavailable)
            return
        }
        for sessionID in removableIDs {
            CockpitRunningSessionMemory.forgetRestartRecovery(sessionID)
            runtimeStore.remove(sessionID)
            windowRegistry.release(sessionID, for: currentWindowID)
        }
        await pruneRetiredDefaultsEntries()
        persistWindowLayout()
        let tileIDs = Set(removableIDs.map(\.rawValue))
        Task.detached(priority: .utility) { ClaudeBridgeRetention.remove(tiles: tileIDs) }
        if announce {
            projectNotice = closedTileCleanupNotice(count: removableIDs.count)
        }
    }

    private func requireClosedCleanupTarget(_ session: WorkspaceSession, tiles: [WorkspaceTilePresentation]) throws {
        guard orchestration?.projectLeadClosureRole(
            projectID: session.projectID, sessionID: session.id,
        ) == .nonLead else {
            throw NativeControlError("PROJECT_LEAD_DUTY: project contact must be released before cleanup.")
        }
        guard let current = allWorkspaceSessions.first(where: { $0.id == session.id }),
              current.projectID == session.projectID, current.accountID == session.accountID,
              current.effectiveHistoryAccountID == session.effectiveHistoryAccountID,
              current.threadID == session.threadID, current.path == session.path,
              runtimeStore.runtime(for: current.id)?.lifecycle.isRunning != true,
              let expected = tiles.first(where: { $0.sessionID == session.id }), expected.visibility == .closed,
              workspaceTiles.tiles.first(where: { $0.sessionID == session.id }) == expected else {
            throw NativeControlError("TARGET_CHANGED: closed session was reopened or reassigned during cleanup.")
        }
    }
}

/// Closed tiles leave the Cockpit after `retention` when their process ended and no open task names
/// them (user decision 12.11.2026). On 1893, 1575 of 1620 tiles were closed and never removed since
/// 24.9.; every one ran through the facts, the question loop and the persisted supervision list.
enum CockpitClosedTileRetention {
    static let retention: TimeInterval = 7 * 24 * 3600
    /// Ceiling per housekeeping pass: a backlog clears over several passes instead of one long run
    /// of frontend/server stops. Raise it only with a measured pass duration.
    static let batchLimit = 100
    /// Without a backlog one pass an hour suffices; a full batch is followed at the next housekeeping.
    static let interval: TimeInterval = 3600
    @MainActor static var nextPass = Date.distantPast

    /// The close record when one exists (the record list keeps the newest 300), else the tile's
    /// last change, which closing sets.
    static func isExpired(closedAt: Date?, now: Date) -> Bool {
        guard let closedAt else { return false }
        return now.timeIntervalSince(closedAt) >= retention
    }
}

extension CockpitRootView {
    func retireExpiredClosedTiles(now: Date = Date()) async {
        guard isPrimaryWindow, now >= CockpitClosedTileRetention.nextPass else { return }
        CockpitClosedTileRetention.nextPass = now.addingTimeInterval(CockpitClosedTileRetention.interval)
        let closedDates = CockpitClosedTiles.closedDates()
        let openOwners = Set((orchestration?.state.tasks ?? []).filter { !$0.isArchived }
            .compactMap(\.responsibleSession?.sessionID))
        let tiles = Dictionary(workspaceTiles.tiles.map { ($0.sessionID, $0) }) { first, _ in first }
        let expired = workspaceTiles.closedSessions(in: allWorkspaceSessions).lazy.filter { session in
            !isChat(session) && !openOwners.contains(session.id)
                && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true
                && orchestration?
                .projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) == .nonLead
                && CockpitClosedTileRetention.isExpired(
                    closedAt: closedDates[session.id.rawValue.uuidString] ?? tiles[session.id]?.updatedAt,
                    now: now,
                )
        }.prefix(CockpitClosedTileRetention.batchLimit).map(\.id)
        // Archived tiles are live: their bridge files stay until the retention removes the tile.
        let liveTiles = Set(allWorkspaceSessions.map(\.id.rawValue))
        let swept = await Task.detached(priority: .utility) {
            ClaudeBridgeRetention.sweepOrphans(isLive: liveTiles.contains)
        }.value
        if swept > 0 {
            CockpitOrchestrationLog.logger.notice("bridge file sweep removed \(swept, privacy: .public)")
        }
        guard !expired.isEmpty else { return }
        if expired.count == CockpitClosedTileRetention.batchLimit {
            CockpitClosedTileRetention.nextPass = now
        }
        CockpitOrchestrationLog.logger.notice("closed tile retention removes \(expired.count, privacy: .public)")
        await removeClosedTiles(Set(expired), announce: false)
    }
}
