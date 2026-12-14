import CoreDomain

extension CockpitRootView {
    /// Sessions whose tile is still open. A closed tile stays in the workspace (restorable under
    /// „Geschlossene Kacheln“) but no longer works, so it must not keep claiming files.
    var openTileSessionIDs: Set<SessionID> {
        let closed = Set(workspaceTiles.tiles.filter { $0.visibility == .closed }.map(\.sessionID))
        return Set(workspaceSessions.map(\.id)).subtracting(closed)
    }

    /// Sessions whose entries stay: an open tile, or a closed one whose process still runs, since a
    /// close is confirmed only once it ended and may still fail and reopen the tile. `nil` until the
    /// workspace was restored without failure: an empty restore must not retire everything.
    var retainedEntrySessionIDs: Set<SessionID>? {
        guard didBootstrapWorkspace, persistenceController.restoreFailure == nil else { return nil }
        return openTileSessionIDs.union(workspaceSessions.map(\.id).filter {
            runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true
        })
    }
}
