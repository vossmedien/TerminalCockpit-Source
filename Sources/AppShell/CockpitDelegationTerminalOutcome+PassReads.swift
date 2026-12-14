import CoreDomain
import Foundation

@MainActor
final class EndedWorkerPassReads {
    private var tiles: [WorkspaceSession]
    private var index: [SessionID: Int] = [:]
    private var ids: Set<SessionID>?
    private var memory: Set<UUID>?
    private let loadMemory: () -> Set<UUID>
    /// How often this pass indexed the tiles; a test reads it to prove one index per unchanged pass.
    private(set) var indexBuilds = 0

    init(
        _ tiles: [WorkspaceSession],
        loadMemory: @escaping () -> Set<UUID> = { CockpitRunningSessionMemory.load() },
    ) {
        self.tiles = tiles
        self.loadMemory = loadMemory
        reindex()
    }

    /// Whether `live` is the very list this pass indexed; re-indexes it otherwise. True: a lookup made
    /// before still describes the live tiles.
    @discardableResult
    func follow(_ live: [WorkspaceSession]) -> Bool {
        guard !Self.sameStorage(tiles, live) else { return true }
        tiles = live
        reindex()
        return false
    }

    func session(_ id: SessionID) -> WorkspaceSession? {
        index[id].map { tiles[$0] }
    }

    var sessionIDs: Set<SessionID> {
        if let ids {
            return ids
        }
        let built = Set(index.keys)
        ids = built
        return built
    }

    var remembered: Set<UUID> {
        if let memory {
            return memory
        }
        let loaded = loadMemory()
        memory = loaded
        return loaded
    }

    private func reindex() {
        var built: [SessionID: Int] = [:]
        built.reserveCapacity(tiles.count)
        for position in tiles.indices where built[tiles[position].id] == nil {
            // The first tile of an ID wins, as `first(where:)` did.
            built[tiles[position].id] = position
        }
        index = built
        ids = nil
        memory = nil
        indexBuilds += 1
    }

    /// Equal storage means equal elements: the pass holds `held`, so the live list cannot have been
    /// changed in place since.
    static func sameStorage(_ held: [WorkspaceSession], _ live: [WorkspaceSession]) -> Bool {
        guard held.count == live.count else { return false }
        guard !held.isEmpty else { return true }
        return held.withUnsafeBufferPointer { heldBuffer in
            live.withUnsafeBufferPointer { $0.baseAddress == heldBuffer.baseAddress }
        }
    }
}
