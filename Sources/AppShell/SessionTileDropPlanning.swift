import CoreDomain
import CoreGraphics
import Foundation

struct SessionTileMovePlan: Equatable {
    let order: [SessionID]
    let preferences: [UUID: SessionTileLayoutPreference]
    let frames: [SessionID: CGRect]
    let endsArrangement: Bool
}

extension SessionTileMove {
    /// A modifier splits the target's footprint; a vacant drop fills the row's remaining space;
    /// a drop below the grid gives the source a full row of its own at the end.
    static func plan(
        _ order: [SessionID], preferences: [SessionTileLayoutPreference], source: SessionID,
        slot: SessionTileDropSlot, drop: (fraction: CGFloat, shift: Bool), width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> SessionTileMovePlan? {
        guard order.count == preferences.count, source != slot.target,
              let sourceIndex = order.firstIndex(of: source),
              let targetIndex = order.firstIndex(of: slot.target) else { return nil }
        let rows = geometry.rows(preferences, width: width)
        guard let from = rows.firstIndex(where: { $0.indices.contains(sourceIndex) }),
              let to = rows.firstIndex(where: { $0.indices.contains(targetIndex) }) else { return nil }
        var groups = rows.map { $0.indices.map { order[$0] } }
        var sizes = materialized(order, rows: rows, width: width, geometry: geometry)
        // Alone in the last row already: a new row would show the same grid.
        if slot.opensRow, groups[from] == [source], from == groups.count - 1 {
            return nil
        }
        guard let destination = slot.opensRow ? 1 : destinationShare(
            source: source, slot: slot, split: drop.shift, sameRow: from == to,
            targetRow: groups[to], sizes: sizes, width: width, geometry: geometry,
        ) else { return nil }
        groups[from].removeAll { $0 == source }
        if slot.opensRow || from != to {
            for id in groups[from] {
                sizes[id.rawValue]?.widthShare = 1 / CGFloat(groups[from].count)
            }
        }
        guard insert(source, at: slot, after: drop.fraction >= 0.5, into: &groups, row: to) else { return nil }
        if drop.shift, !slot.fillsVacancy, !slot.opensRow {
            sizes[slot.target.rawValue]?.widthShare = destination
        }
        sizes[source.rawValue] = .init(widthShare: destination, height: rows[slot.opensRow ? from : to].height)
        for group in groups {
            for id in group {
                sizes[id.rawValue]?.endsRow = id == group.last
            }
        }
        return finalPlan(groups.flatMap(\.self), sizes: sizes, width: width, geometry: geometry)
    }

    private static func insert(
        _ source: SessionID, at slot: SessionTileDropSlot, after: Bool, into groups: inout [[SessionID]], row: Int,
    ) -> Bool {
        if slot.opensRow {
            groups.append([source])
            return true
        }
        guard let target = groups[row].firstIndex(of: slot.target) else { return false }
        groups[row].insert(source, at: target + (slot.fillsVacancy || after ? 1 : 0))
        return true
    }

    private static func destinationShare(
        source: SessionID, slot: SessionTileDropSlot, split: Bool, sameRow: Bool,
        targetRow: [SessionID], sizes: [UUID: SessionTileLayoutPreference], width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> CGFloat? {
        let sourceShare = sizes[source.rawValue]?.widthShare ?? 1
        let targetShare = sizes[slot.target.rawValue]?.widthShare ?? 1
        let share: CGFloat
        if slot.fillsVacancy {
            // Only a lone sized tile leaves trailing space; rows of several tiles always fill.
            guard !sameRow, targetRow.last == slot.target else { return nil }
            share = 1 - targetRow.reduce(CGFloat.zero) { $0 + (sizes[$1.rawValue]?.widthShare ?? 1) }
        } else if split {
            guard targetRow.count + (sameRow ? 0 : 1) <= geometry.free.capacity(width: width) else { return nil }
            share = (targetShare + (sameRow ? sourceShare : 0)) / 2
        } else {
            return sourceShare
        }
        guard share * (geometry.sanitized(width) + geometry.spacing) - geometry.spacing
            >= geometry.minimumWidth - SessionTileGridGeometry.tolerance else { return nil }
        return share
    }

    /// Freeze rendered rows before editing so an unrelated row cannot move into the vacancy.
    private static func materialized(
        _ order: [SessionID], rows: [SessionTileGridGeometry.Row], width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> [UUID: SessionTileLayoutPreference] {
        var result: [UUID: SessionTileLayoutPreference] = [:]
        for row in rows {
            for (offset, index) in row.indices.enumerated() {
                result[order[index].rawValue] = .init(
                    widthShare: geometry.share(of: row.widths[offset], width: width), height: row.height,
                    endsRow: index == row.indices.last,
                )
            }
        }
        return result
    }

    private static func finalPlan(
        _ moved: [SessionID], sizes: [UUID: SessionTileLayoutPreference], width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> SessionTileMovePlan {
        let layout = geometry.free
        let preferences = moved.map { sizes[$0.rawValue] ?? .standard }
        let weighted = SessionTileLegacyLayout.withCompatibleWeights(
            preferences, rows: layout.rows(preferences, width: width), width: width, geometry: layout,
        )
        let frames = layout.frames(weighted, width: width)
        return SessionTileMovePlan(
            order: moved, preferences: Dictionary(zip(moved.map(\.rawValue), weighted)) { first, _ in first },
            frames: Dictionary(zip(moved, frames)) { first, _ in first }, endsArrangement: geometry.isArranged,
        )
    }
}
