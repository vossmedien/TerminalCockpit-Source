import CoreDomain
import CoreGraphics
import Foundation
import Observation

/// Computes an even grid for the visible tiles: equal columns and rows that fill the visible
/// height, with tiles close to a terminal-friendly aspect ratio.
enum SessionGridArrangement {
    static let columnsKey = "cockpit.grid.arranged-columns-by-view"

    /// Arranged column counts per grid view, stored as "view=columns;…".
    static func columns(in stored: String, view: String) -> Int {
        stored.split(separator: ";").compactMap { entry -> (String, Int)? in
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let value = Int(parts[1]) else { return nil }
            return (String(parts[0]), value)
        }.first { $0.0 == view }?.1 ?? 0
    }

    static func storing(_ columns: Int, in stored: String, view: String) -> String {
        var entries = stored.split(separator: ";").map(String.init).filter { !$0.hasPrefix(view + "=") }
        if columns > 0 {
            entries.append("\(view)=\(columns)")
        }
        return entries.suffix(40).joined(separator: ";")
    }

    /// Grid header and paddings above the tiles, so arranged rows fill the visible area.
    static let chromeHeight: CGFloat = 176

    struct Result: Equatable {
        let columns: Int
        let preference: SessionTileLayoutPreference
    }

    /// Narrowest arranged tile that still reads comfortably as a terminal.
    static let comfortableWidth: CGFloat = 460

    /// Width a terminal tile may use per point of height before extra width stops helping.
    static let usefulAspect: CGFloat = 1.2

    /// The split whose tiles get the most usable terminal area on screen: each tile counts with
    /// its width, capped at 1.2 × its visible height. Tiles never get smaller than the minimum
    /// height; the grid then scrolls. Up to three tiles share a row whenever minimum widths fit.
    /// Larger counts keep the usable-size score and prefer more columns on a tie.
    static func arrange(
        count: Int, available: CGSize, spacing: CGFloat, capacity: Int, prefersSingleRowForThree _: Bool = true,
    ) -> Result? {
        guard count > 0, capacity > 0, available.width > 0, available.height > 0 else { return nil }
        let comfortable = (1 ... min(capacity, count)).filter { columns in
            (available.width - spacing * CGFloat(columns - 1)) / CGFloat(columns) >= comfortableWidth
        }
        let scoredColumns = comfortable.max { lhs, rhs in
            let lhsScore = usefulSize(count: count, columns: lhs, available: available, spacing: spacing)
            let rhsScore = usefulSize(count: count, columns: rhs, available: available, spacing: spacing)
            if abs(lhsScore - rhsScore) >= 1 {
                return lhsScore < rhsScore
            }
            return lhs < rhs
        } ?? 1
        let minimumHeight = SessionTileLayout.minimumHeight
        let columns = if count <= 3 {
            min(count, min(capacity, SessionTileGridGeometry(spacing: spacing).capacity(width: available.width)))
        } else {
            scoredColumns
        }
        let rows = Int((Double(count) / Double(columns)).rounded(.up))
        let height = ((available.height - spacing * CGFloat(rows - 1)) / CGFloat(rows)).rounded(.down)
        return Result(
            columns: columns,
            preference: .init(height: max(height, minimumHeight)),
        )
    }

    private static func usefulSize(count: Int, columns: Int, available: CGSize, spacing: CGFloat) -> CGFloat {
        let rows = CGFloat(Int((Double(count) / Double(columns)).rounded(.up)))
        let width = (available.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        // Only what fits on screen counts: a row taller than its share of the window needs scrolling.
        let height = max(0, (available.height - spacing * (rows - 1)) / rows)
        return min(width, height * usefulAspect)
    }

    /// Explicit arrangement groups real families at their first visible member, parents first.
    /// Hidden parents still connect siblings; only retained delegations group work.
    static func grouped(_ order: [SessionID], projection: SessionConnectionProjection) -> [SessionID] {
        let ranks = Dictionary(order.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        var grouped = Set<SessionID>(), emitted = Set<SessionID>()
        var result: [SessionID] = []
        for seed in order where !grouped.contains(seed) {
            let members = family(containing: seed, projection: projection)
            grouped.formUnion(members)
            let visible = members.filter { ranks[$0] != nil }.sorted {
                (ranks[$0] ?? Int.max) < (ranks[$1] ?? Int.max)
            }
            let hasRoot = members.contains { id in
                projection.connections(for: id).allSatisfy { $0.relation != .requester }
            }
            // A malformed cyclic family has no parent-first order; use a stable seed instead.
            if !hasRoot, let seed = members.min(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
                appendAncestors(of: seed, projection: projection, ranks: ranks, emitted: &emitted, result: &result)
            }
            for id in visible {
                appendAncestors(of: id, projection: projection, ranks: ranks, emitted: &emitted, result: &result)
            }
        }
        return result
    }

    private static func family(containing seed: SessionID, projection: SessionConnectionProjection) -> Set<SessionID> {
        var members = Set<SessionID>(), pending = [seed]
        while let id = pending.popLast() {
            guard members.insert(id).inserted else { continue }
            pending += projection.connections(for: id).map(\.peerID)
        }
        return members
    }

    /// Iterative ancestor traversal also bounds cyclic or incomplete retained relationships.
    private static func appendAncestors(
        of seed: SessionID, projection: SessionConnectionProjection, ranks: [SessionID: Int],
        emitted: inout Set<SessionID>, result: inout [SessionID],
    ) {
        var pending = [(seed, false)]
        while let (id, append) = pending.popLast() {
            if append {
                if ranks[id] != nil {
                    result.append(id)
                }
            } else if emitted.insert(id).inserted {
                pending.append((id, true))
                let parents = projection.connections(for: id).filter { $0.relation == .requester }.map(\.peerID)
                    .sorted { (ranks[$0] ?? Int.max, $0.rawValue.uuidString)
                        < (ranks[$1] ?? Int.max, $1.rawValue.uuidString)
                    }
                pending += parents.reversed().map { ($0, false) }
            }
        }
    }
}

/// Only successful new-session placement queues arrangement; restore and status changes do not.
@MainActor
@Observable
final class SessionGridCreationArrangement {
    static let shared = SessionGridCreationArrangement()
    private var pendingByView: [String: Set<SessionID>] = [:]

    func created(_ session: WorkspaceSession, previousTiles: WorkspaceTileCollection = WorkspaceTileCollection()) {
        guard !previousTiles.tiles.contains(where: { $0.sessionID == session.id }) else { return }
        for destination in [SidebarDestination.allProjects, .project(session.projectID)] {
            pendingByView[destination.storageKey, default: []].insert(session.id)
        }
    }

    func pending(in view: String) -> Set<SessionID> {
        pendingByView[view] ?? []
    }

    /// Consume the current visible batch once, after the view has a usable viewport.
    func consume(in view: String, visible: Set<SessionID>) -> Bool {
        let pending = pending(in: view)
        guard !pending.isDisjoint(with: visible) else { return false }
        pendingByView[view] = pending.subtracting(visible)
        return true
    }
}
