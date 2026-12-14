import CompanionAPI
import CoreDomain
import Foundation
import Observation
import OrchestrationFeature

@MainActor
final class CockpitCompanionProjectMemo {
    struct Key: Equatable {
        let bindings: [UUID: CompanionSessionBinding]
        let native: [SessionID: OrchestrationRuntimeSnapshot]
        let openSessionIDs: Set<SessionID>
        let replies: [CompanionChatMessage]
        let inventoryReady: Bool
        let workAllowed: Bool
    }

    private struct Entry {
        let key: Key
        let value: [CompanionProjectCoordinationSnapshot]
        let builtAt: Date
        let lookups: [CockpitCompanionLeadTiles.Lookup]
        let staleness: ObservationStaleness
    }

    static let shared = CockpitCompanionProjectMemo(maximumAge: 30)

    let maximumAge: TimeInterval
    private var entry: Entry?
    private let generations = ObservationGeneration()
    /// Builds so far; a test reads it to prove that an unchanged tick builds nothing.
    private(set) var builds = 0

    init(maximumAge: TimeInterval) {
        self.maximumAge = maximumAge
    }

    func snapshots(
        key: Key, tiles: CockpitCompanionLeadTiles, now: Date,
        build: (CockpitCompanionLeadTiles) -> [CompanionProjectCoordinationSnapshot],
    ) -> [CompanionProjectCoordinationSnapshot] {
        if let entry, entry.key == key, !entry.staleness.isStale, now >= entry.builtAt,
           now.timeIntervalSince(entry.builtAt) < maximumAge, tiles.resolves(entry.lookups) {
            return entry.value
        }
        let staleness = ObservationStaleness(generations)
        let value = withObservationTracking {
            build(tiles)
        } onChange: {
            staleness.mark()
        }
        builds += 1
        entry = Entry(key: key, value: value, builtAt: now, lookups: tiles.lookups, staleness: staleness)
        return value
    }

    func reset() {
        entry = nil
    }
}

/// The open tiles by ID for one tick, and the lead tiles a build looked up in them, so a later tick
/// can tell whether each lookup still yields the same tile.
@MainActor
final class CockpitCompanionLeadTiles {
    struct Lookup: Equatable {
        let lead: ProjectLeadBinding
        let tile: SessionID?
    }

    private let tiles: [WorkspaceSession]
    private let positions: [SessionID: Int]
    private(set) var lookups: [Lookup] = []

    init(_ tiles: [WorkspaceSession]) {
        self.tiles = tiles
        var positions: [SessionID: Int] = [:]
        positions.reserveCapacity(tiles.count)
        for position in tiles.indices where positions[tiles[position].id] == nil {
            positions[tiles[position].id] = position
        }
        self.positions = positions
    }

    var openSessionIDs: Set<SessionID> {
        Set(positions.keys)
    }

    /// The tile of `lead`, as `projectLeadSession` finds it, recorded for `resolves`.
    func session(_ lead: ProjectLeadBinding) -> WorkspaceSession? {
        let session = resolve(lead)
        lookups.append(Lookup(lead: lead, tile: session?.id))
        return session
    }

    func resolves(_ earlier: [Lookup]) -> Bool {
        earlier.allSatisfy { resolve($0.lead)?.id == $0.tile }
    }

    private func resolve(_ lead: ProjectLeadBinding) -> WorkspaceSession? {
        guard let position = positions[lead.sessionID] else { return nil }
        let session = tiles[position]
        guard session.projectID == lead.projectID, session.accountID == lead.accountID,
              session.effectiveHistoryAccountID == lead.historyAccountID,
              session.threadID == lead.threadID else { return nil }
        return session
    }
}
