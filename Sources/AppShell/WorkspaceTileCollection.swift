import CoreDomain
import Foundation
import PersistenceAPI

struct WorkspaceTilePresentation: Equatable, Identifiable {
    let id: UUID
    var projectID: ProjectID
    var sessionID: SessionID
    var visibility: PersistedWorkspaceTileVisibility
    var sortOrder: Int
    var updatedAt: Date
}

struct WorkspaceTileCollection: Equatable {
    private(set) var tiles: [WorkspaceTilePresentation] = [] {
        didSet { visibleIDs = Self.visibleIDs(tiles) }
    }

    /// `isVisible` runs per session in every status pass; a scan over all tiles (826 closed ones
    /// in the field) made that quadratic. Derived from `tiles` on every change.
    private var visibleIDs: Set<SessionID> = []

    init() {}

    init(workspace: PersistedWorkspace, sessions: [WorkspaceSession]) {
        let sessionByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let hasPersistedSessionTiles = workspace.tiles.contains { $0.sessionID != nil }
        var restored: [WorkspaceTilePresentation] = []
        var represented = Set<SessionID>()

        for tile in workspace.tiles {
            guard let sessionID = tile.sessionID,
                  let session = sessionByID[sessionID],
                  represented.insert(session.id).inserted
            else { continue }
            restored.append(WorkspaceTilePresentation(
                id: tile.id,
                projectID: session.projectID,
                sessionID: session.id,
                visibility: tile.visibility,
                sortOrder: tile.sortOrder,
                updatedAt: tile.updatedAt,
            ))
        }

        for (index, session) in sessions.enumerated() where !represented.contains(session.id) {
            restored.append(WorkspaceTilePresentation(
                id: session.id.rawValue,
                projectID: session.projectID,
                sessionID: session.id,
                visibility: hasPersistedSessionTiles ? .closed : .visible,
                sortOrder: restored.count + index,
                updatedAt: session.updatedAt,
            ))
        }
        tiles = Self.normalized(restored)
        visibleIDs = Self.visibleIDs(tiles)
    }

    private static func visibleIDs(_ tiles: [WorkspaceTilePresentation]) -> Set<SessionID> {
        Set(tiles.lazy.filter { $0.visibility == .visible }.map(\.sessionID))
    }

    func visibleSessions(in sessions: [WorkspaceSession]) -> [WorkspaceSession] {
        matchingSessions(for: .visible, in: sessions)
    }

    func closedSessions(in sessions: [WorkspaceSession]) -> [WorkspaceSession] {
        matchingSessions(for: .closed, in: sessions)
    }

    func isVisible(_ sessionID: SessionID) -> Bool {
        visibleIDs.contains(sessionID)
    }

    mutating func close(_ session: WorkspaceSession) {
        setVisibility(.closed, for: session)
    }

    /// Undo only the exact pending tile change, never another tile or a later change to this one.
    @discardableResult
    mutating func restoreTile(
        _ expected: WorkspaceTilePresentation?, from previous: WorkspaceTileCollection,
    ) -> Bool {
        guard let expected, let index = tiles.firstIndex(where: { $0.sessionID == expected.sessionID }),
              tiles[index] == expected else { return false }
        if let original = previous.tiles.first(where: { $0.sessionID == expected.sessionID }) {
            tiles[index] = original
        } else {
            tiles.remove(at: index)
        }
        return true
    }

    mutating func reopen(_ session: WorkspaceSession) {
        setVisibility(.visible, for: session)
    }

    mutating func addVisible(_ session: WorkspaceSession) {
        guard !tiles.contains(where: { $0.sessionID == session.id }) else {
            reopen(session)
            return
        }
        tiles.append(WorkspaceTilePresentation(
            id: UUID(),
            projectID: session.projectID,
            sessionID: session.id,
            visibility: .visible,
            sortOrder: nextSortOrder,
            updatedAt: Date(),
        ))
    }

    mutating func show(_ session: WorkspaceSession, replacing current: WorkspaceSession) {
        let targetPresentation = tiles.first { $0.sessionID == session.id && session.id != current.id }
        tiles.removeAll { $0.sessionID == session.id && session.id != current.id }
        guard let index = tiles.firstIndex(where: { $0.sessionID == current.id }) else {
            addVisible(session)
            return
        }
        let currentPresentation = tiles[index]
        tiles[index].projectID = session.projectID
        tiles[index].sessionID = session.id
        tiles[index].visibility = .visible
        tiles[index].updatedAt = Date()
        guard current.threadID != nil, current.id != session.id else { return }
        tiles.append(WorkspaceTilePresentation(
            id: targetPresentation?.id ?? UUID(),
            projectID: current.projectID,
            sessionID: current.id,
            visibility: .closed,
            sortOrder: targetPresentation?.sortOrder ?? max(nextSortOrder, currentPresentation.sortOrder + 1),
            updatedAt: Date(),
        ))
    }

    mutating func remove(sessionID: SessionID) {
        tiles.removeAll { $0.sessionID == sessionID }
    }

    mutating func remove(projectID: ProjectID) {
        tiles.removeAll { $0.projectID == projectID }
    }

    @discardableResult
    mutating func moveVisible(_ sourceID: SessionID, before targetID: SessionID) -> Bool {
        guard sourceID != targetID else { return false }
        let ordered = Self.normalized(tiles)
        let visibleSlots = ordered.indices.filter { ordered[$0].visibility == .visible }
        var visibleTiles = visibleSlots.map { ordered[$0] }
        guard let sourceIndex = visibleTiles.firstIndex(where: { $0.sessionID == sourceID }),
              visibleTiles.contains(where: { $0.sessionID == targetID })
        else { return false }

        let originalOrder = visibleTiles.map(\.sessionID)
        var moved = visibleTiles.remove(at: sourceIndex)
        guard let targetIndex = visibleTiles.firstIndex(where: { $0.sessionID == targetID }) else {
            return false
        }
        moved.updatedAt = Date()
        visibleTiles.insert(moved, at: targetIndex)
        guard visibleTiles.map(\.sessionID) != originalOrder else { return false }

        var reordered = ordered
        for (slot, tile) in zip(visibleSlots, visibleTiles) {
            reordered[slot] = tile
        }
        for index in reordered.indices {
            reordered[index].sortOrder = index
        }
        tiles = reordered
        return true
    }

    /// Puts the given visible tiles into this order within the places they already take; tiles
    /// not named (hidden by a filter, closed) keep their place.
    @discardableResult
    mutating func reorderVisible(_ order: [SessionID]) -> Bool {
        let ordered = Self.normalized(tiles)
        let named = Set(order)
        let slots = ordered.indices
            .filter { ordered[$0].visibility == .visible && named.contains(ordered[$0].sessionID) }
        let byID = Dictionary(slots.map { (ordered[$0].sessionID, ordered[$0]) }) { first, _ in first }
        let placed = order.compactMap { byID[$0] }
        guard placed.count == slots.count, placed.map(\.sessionID) != slots.map({ ordered[$0].sessionID }) else {
            return false
        }
        var reordered = ordered
        for (slot, tile) in zip(slots, placed) where reordered[slot].sessionID != tile.sessionID {
            reordered[slot] = tile
            reordered[slot].updatedAt = Date()
        }
        for index in reordered.indices {
            reordered[index].sortOrder = index
        }
        tiles = reordered
        return true
    }

    func persisted(using sessions: [WorkspaceSession]) -> [PersistedWorkspaceTile] {
        let sessionByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        return Self.normalized(tiles).compactMap { tile in
            // A session without a native thread is still a tile: a provider change on a closed one
            // saved it for a fresh start.
            guard let session = sessionByID[tile.sessionID] else { return nil }
            return PersistedWorkspaceTile(
                id: tile.id,
                projectID: tile.projectID,
                sessionID: session.id,
                visibility: tile.visibility,
                sortOrder: tile.sortOrder,
                updatedAt: tile.updatedAt,
            )
        }
    }
}

private extension WorkspaceTileCollection {
    var nextSortOrder: Int {
        (tiles.map(\.sortOrder).max() ?? -1) + 1
    }

    func matchingSessions(
        for visibility: PersistedWorkspaceTileVisibility,
        in sessions: [WorkspaceSession],
    ) -> [WorkspaceSession] {
        let sessionByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        return Self.normalized(tiles)
            .filter { $0.visibility == visibility }
            .compactMap { sessionByID[$0.sessionID] }
    }

    mutating func setVisibility(
        _ visibility: PersistedWorkspaceTileVisibility,
        for session: WorkspaceSession,
    ) {
        guard let index = tiles.firstIndex(where: { $0.sessionID == session.id }) else {
            addVisible(session)
            if visibility == .closed {
                setVisibility(.closed, for: session)
            }
            return
        }
        tiles[index].visibility = visibility
        tiles[index].updatedAt = Date()
    }

    static func normalized(_ tiles: [WorkspaceTilePresentation]) -> [WorkspaceTilePresentation] {
        tiles.sorted {
            if $0.sortOrder != $1.sortOrder {
                return $0.sortOrder < $1.sortOrder
            }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}
