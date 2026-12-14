import CoreDomain
import Foundation

/// The tiles of one `project-lead-assignments` pass, indexed by project and by ID (perf-1981 fix 1).
/// Each project used to scan all ~1100 tiles, so a pass cost projects × sessions on the main actor.
///
/// Lookups stay exact: like `EndedWorkerPassReads`, every lookup compares the live tile list with the
/// held one by storage, so an await inside the pass never sees stale tiles. The first lookup after a
/// change scans like before; a second lookup on the same list builds the index it needs. A list that
/// changes before every lookup therefore costs no more than the former scans.
@MainActor
final class ProjectLeadPassIndex {
    /// The index of the running pass; `hasLiveProjectWork` and `accountMovedTaskLead` use it while set.
    static var current: ProjectLeadPassIndex?
    private var tiles: [WorkspaceSession]
    private var scannedSinceChange = false
    private var byProject: [ProjectID: [Int]]?
    private var byID: [SessionID: [Int]]?
    /// How often an index was built; at most one per kind for an unchanged pass.
    private(set) var indexBuilds = 0
    /// Tiles visited by scans, index builds and lookups; a test reads it to bound the pass's work.
    private(set) var visits = 0

    init(_ tiles: [WorkspaceSession]) {
        self.tiles = tiles
    }

    /// The tiles of `project` in list order, as `live.filter { $0.projectID == project }`.
    func sessions(in project: ProjectID, live: [WorkspaceSession]) -> [WorkspaceSession] {
        follow(live)
        guard let index = byProject ?? build(\.projectID) else { return scan { $0.projectID == project } }
        byProject = index
        return lookup(index[project])
    }

    /// The tiles with `id` in list order, as `live.filter { $0.id == id }`.
    func sessions(withID id: SessionID, live: [WorkspaceSession]) -> [WorkspaceSession] {
        follow(live)
        guard let index = byID ?? build(\.id) else { return scan { $0.id == id } }
        byID = index
        return lookup(index[id])
    }

    private func follow(_ live: [WorkspaceSession]) {
        guard !EndedWorkerPassReads.sameStorage(tiles, live) else { return }
        tiles = live
        scannedSinceChange = false
        byProject = nil
        byID = nil
    }

    /// The index by `key`, or nil when this is the first lookup since the list changed.
    private func build<Key: Hashable>(_ key: KeyPath<WorkspaceSession, Key>) -> [Key: [Int]]? {
        guard scannedSinceChange else { return nil }
        var built: [Key: [Int]] = [:]
        for position in tiles.indices {
            built[tiles[position][keyPath: key], default: []].append(position)
        }
        visits += tiles.count
        indexBuilds += 1
        return built
    }

    private func scan(_ matches: (WorkspaceSession) -> Bool) -> [WorkspaceSession] {
        scannedSinceChange = true
        visits += tiles.count
        return tiles.filter(matches)
    }

    private func lookup(_ positions: [Int]?) -> [WorkspaceSession] {
        guard let positions else { return [] }
        visits += positions.count
        return positions.map { tiles[$0] }
    }
}
