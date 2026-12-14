import CoreGraphics

/// The outcome of resizing one tile: every tile's new size and frame. The preview draws these
/// frames and releasing the pointer applies exactly these sizes.
struct SessionTileResizePlan: Equatable {
    let index: Int
    let original: [SessionTileLayoutPreference]
    let preferences: [SessionTileLayoutPreference]
    let previousFrames: [CGRect]
    let frames: [CGRect]
    /// Arranged grids become free once a tile is resized by hand.
    let endsArrangement: Bool

    var frame: CGRect {
        frames[index]
    }

    var changedIndices: [Int] {
        preferences.indices.filter { preferences[$0] != original[$0] }
    }

    /// The other tiles that visibly move or change size; converting sizes back and forth leaves
    /// differences far below a point, which do not count.
    var movedIndices: [Int] {
        frames.indices.filter { index in
            let (new, old) = (frames[index], previousFrames[index])
            return index != self.index && [
                new.minX - old.minX, new.minY - old.minY, new.width - old.width, new.height - old.height,
            ].contains { abs($0) > 0.5 }
        }
    }
}

/// Resizing a tile to the dragged size, limited only by the minimum tile size and the row width.
/// Neighbors yield down to their minimum width, then wrap to the following row.
enum SessionTileResizing {
    /// Neighbors on the dragged side yield first, then the opposite side, then the row wraps.
    enum Side {
        case leading
        case trailing
    }

    /// `growth` is how much larger the tile gets; negative values make it smaller. A top edge
    /// (`fromTop`) moves the boundary to the row above, so that edge follows the pointer too.
    static func plan(
        _ preferences: [SessionTileLayoutPreference],
        index: Int,
        growth: CGSize,
        side: Side,
        fromTop: Bool = false,
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> SessionTileResizePlan? {
        guard preferences.indices.contains(index) else { return nil }
        let width = geometry.sanitized(width)
        let rows = geometry.rows(preferences, width: width)
        guard let rowIndex = rows.firstIndex(where: { $0.indices.contains(index) }) else { return nil }
        var result = materialized(preferences, rows: rows, width: width, geometry: geometry)
        if growth.width != 0 {
            resizeWidth(
                &result,
                rows: rows,
                rowIndex: rowIndex,
                index: index,
                growth: growth.width,
                side: side,
                width: width,
                geometry,
            )
        }
        if growth.height != 0 {
            resizeHeight(&result, rows: rows, rowIndex: rowIndex, growth: growth.height, fromTop: fromTop, geometry)
        }
        return plan(preferences, result, index: index, width: width, geometry: geometry)
    }

    private static func resizeWidth(
        _ preferences: inout [SessionTileLayoutPreference], rows: [SessionTileGridGeometry.Row],
        rowIndex: Int, index: Int, growth: CGFloat, side: Side, width: CGFloat, _ geometry: SessionTileGridGeometry,
    ) {
        let row = rows[rowIndex]
        let widths = resizedWidths(row, index: index, growth: growth, side: side, width: width, geometry)
        let alone = row.indices.count == 1 && preferences.count > 1
        for (offset, tile) in row.indices.enumerated() {
            preferences[tile].widthShare = geometry.share(of: widths[offset], width: width)
            preferences[tile].endsRow = alone
        }
        // After wrapping, keep the dragged width rather than stretching its new partial row.
        if let wrapped = geometry.free.rows(preferences, width: width).first(where: { $0.indices.contains(index) }),
           wrapped.indices != row.indices, let position = row.indices.firstIndex(of: index),
           let newPosition = wrapped.indices.firstIndex(of: index) {
            let fitted = resizedWidths(
                wrapped, index: index, growth: widths[position] - wrapped.widths[newPosition],
                side: side, width: width, geometry,
            )
            for (offset, tile) in wrapped.indices.enumerated() {
                preferences[tile].widthShare = geometry.share(of: fitted[offset], width: width)
            }
            preferences[index].endsRow = wrapped.indices.count == 1
        }
        // A narrower first tile must not move up; then the row above keeps the widths it shows.
        // Growing can displace later tiles, but shrinking must not pull this row upward.
        if growth < 0, rowIndex > 0,
           geometry.free.rows(preferences, width: width).map(\.indices) != rows.map(\.indices) {
            keepWidths(of: rows[rowIndex - 1], in: &preferences, width: width, geometry: geometry)
        }
    }

    /// Back to the standard size: an even share of its row and the standard height.
    static func reset(
        _ preferences: [SessionTileLayoutPreference],
        index: Int,
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> SessionTileResizePlan? {
        guard preferences.indices.contains(index) else { return nil }
        let width = geometry.sanitized(width)
        let rows = geometry.rows(preferences, width: width)
        guard let row = rows.first(where: { $0.indices.contains(index) }),
              let position = row.indices.firstIndex(of: index)
        else { return nil }
        guard row.indices.count > 1 else {
            var result = materialized(preferences, rows: rows, width: width, geometry: geometry)
            result[index] = .standard
            return plan(preferences, result, index: index, width: width, geometry: geometry)
        }
        let even = (width - geometry.spacing * CGFloat(row.indices.count - 1)) / CGFloat(row.indices.count)
        let standardHeight = geometry.minimumHeight + SessionTileLayout.heightStep
        return plan(
            preferences,
            index: index,
            growth: CGSize(width: even - row.widths[position], height: standardHeight - row.height),
            side: .trailing,
            width: width,
            geometry: geometry,
        )
    }

    /// Materialize grid-dependent widths and fill heights before manual edits.
    static func materialized(
        _ preferences: [SessionTileLayoutPreference],
        rows: [SessionTileGridGeometry.Row],
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> [SessionTileLayoutPreference] {
        let dependsOnGrid = geometry.isArranged
            || preferences.contains { $0.legacy != nil }
            || geometry.capacity(for: preferences, width: width) != geometry.capacity(width: width)
        guard dependsOnGrid else { return preferences }
        let converted = SessionTileLegacyLayout.converted(preferences, width: width, geometry: geometry)
        var result = preferences
        for row in rows {
            for (offset, index) in row.indices.enumerated() {
                result[index] = SessionTileLayoutPreference(
                    widthShare: geometry.share(of: row.widths[offset], width: width),
                    height: geometry.fillRowHeight ?? converted[index].height,
                    endsRow: converted[index].endsRow,
                )
            }
        }
        return result
    }

    private static func keepWidths(
        of row: SessionTileGridGeometry.Row,
        in preferences: inout [SessionTileLayoutPreference],
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) {
        for (offset, index) in row.indices.enumerated() {
            preferences[index].widthShare = geometry.share(of: row.widths[offset], width: width)
        }
    }

    /// The bottom edge makes the whole row taller or lower. The top edge moves the boundary to the
    /// row above instead, which gives up or takes the same height; the first row's top cannot move.
    private static func resizeHeight(
        _ preferences: inout [SessionTileLayoutPreference],
        rows: [SessionTileGridGeometry.Row],
        rowIndex: Int,
        growth: CGFloat,
        fromTop: Bool,
        _ geometry: SessionTileGridGeometry,
    ) {
        let row = rows[rowIndex]
        let minimum = geometry.minimumHeight
        guard fromTop else {
            setHeight(max(minimum, (row.height + growth).rounded()), of: row, in: &preferences)
            return
        }
        guard rowIndex > 0 else { return }
        let above = rows[rowIndex - 1]
        let moved = min(max(growth.rounded(), minimum - row.height), above.height - minimum)
        setHeight(above.height - moved, of: above, in: &preferences)
        setHeight(row.height + moved, of: row, in: &preferences)
    }

    private static func setHeight(
        _ height: CGFloat,
        of row: SessionTileGridGeometry.Row,
        in preferences: inout [SessionTileLayoutPreference],
    ) {
        for tile in row.indices {
            preferences[tile].height = height
        }
    }

    private static func plan(
        _ original: [SessionTileLayoutPreference],
        _ preferences: [SessionTileLayoutPreference],
        index: Int,
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> SessionTileResizePlan {
        let rows = geometry.free.rows(preferences, width: width)
        let weighted = SessionTileLegacyLayout.withCompatibleWeights(
            preferences,
            rows: rows,
            width: width,
            geometry: geometry,
        )
        return SessionTileResizePlan(
            index: index,
            original: original,
            preferences: weighted,
            previousFrames: geometry.frames(original, width: width),
            frames: geometry.free.frames(weighted, width: width),
            endsArrangement: geometry.isArranged,
        )
    }
}

extension SessionTileResizing {
    /// Neighbors share the difference down to their minimum. Any excess wraps through Geometry.
    static func resizedWidths(
        _ row: SessionTileGridGeometry.Row,
        index: Int,
        growth: CGFloat,
        side: Side,
        width: CGFloat,
        _ geometry: SessionTileGridGeometry,
    ) -> [CGFloat] {
        guard let position = row.indices.firstIndex(of: index) else { return row.widths }
        var widths = row.widths
        let minimum = geometry.minimumWidth
        let resized = min(max((widths[position] + growth).rounded(), minimum), width)
        var released = widths[position] - resized
        widths[position] = resized
        let before = Array(0 ..< position)
        let after = Array(position + 1 ..< widths.count)
        for group in side == .leading ? [before, after] : [after, before] where !group.isEmpty {
            guard abs(released) > SessionTileGridGeometry.tolerance else { break }
            let current = group.map { widths[$0] }
            let sum = current.reduce(0, +)
            let target = max(sum + released, CGFloat(group.count) * minimum)
            let updated = SessionTileGridGeometry.distribute(target, proportionalTo: current, minimum: minimum)
            for (offset, tile) in group.enumerated() {
                widths[tile] = updated[offset]
            }
            released -= target - sum
        }
        return widths
    }
}
