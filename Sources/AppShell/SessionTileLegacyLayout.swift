import CoreGraphics

/// Tile sizes saved before tiles took the dragged size (format 1): a flex weight per tile, shared
/// within its row against a budget of two per column, and 64 pt height levels. These rules are kept
/// only to convert such sizes: laid out exactly as those builds did, the converted shares and
/// heights show the same grid.
enum SessionTileLegacyLayout {
    typealias Legacy = SessionTileLayoutPreference.Legacy

    struct Row: Equatable {
        let indices: [Int]
        let widths: [CGFloat]
    }

    /// Legacy sizes as shares and heights. A grid of legacy and untouched tiles converts exactly.
    /// Legacy tiles among newer sizes, such as tiles hidden by a filter while the others were
    /// resized, keep the widths they have in rows of the legacy tiles alone.
    static func converted(
        _ preferences: [SessionTileLayoutPreference],
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> [SessionTileLayoutPreference] {
        let legacyIndices = preferences.indices.filter { preferences[$0].legacy != nil }
        guard !legacyIndices.isEmpty else { return preferences }
        let indices = preferences.allSatisfy { $0.legacy != nil || $0.isAutomatic }
            ? Array(preferences.indices) : legacyIndices
        let tiles = indices.map { preferences[$0].legacy ?? .standard }
        var result = preferences
        for row in rows(tiles, width: width, geometry: geometry) {
            for (offset, position) in row.indices.enumerated() {
                result[indices[position]] = SessionTileLayoutPreference(
                    widthShare: geometry.share(of: row.widths[offset], width: width),
                    height: height(tiles[position], geometry: geometry),
                )
            }
        }
        return result
    }

    /// Level 2 was the standard height and stays automatic.
    private static func height(_ legacy: Legacy, geometry: SessionTileGridGeometry) -> CGFloat? {
        guard legacy.heightLevel != Legacy.standard.heightLevel else { return nil }
        return geometry.minimumHeight + CGFloat(max(legacy.heightLevel, 1) - 1) * SessionTileLayout.heightStep
    }

    static func rows(_ tiles: [Legacy], width: CGFloat, geometry: SessionTileGridGeometry) -> [Row] {
        guard !tiles.isEmpty else { return [] }
        let width = geometry.sanitized(width)
        let capacity = geometry.capacity(width: width)
        return groups(tiles, width: width, geometry: geometry).map { indices in
            let contentWidth = width - geometry.spacing * CGFloat(indices.count - 1)
            let weights = indices.map { CGFloat(tiles[$0].widthWeight) }
            guard tiles.count == 1 else {
                return Row(
                    indices: indices,
                    widths: SessionTileGridGeometry.distribute(
                        contentWidth,
                        proportionalTo: weights,
                        minimum: geometry.minimumWidth,
                    ),
                )
            }
            // A tile alone in the grid could leave free space: its weight against a full row's budget.
            let budget = max(capacity * Legacy.standard.widthWeight, 1)
            let requested = contentWidth * CGFloat(min(tiles[0].widthWeight, budget)) / CGFloat(budget)
            return Row(indices: indices, widths: [min(contentWidth, max(geometry.minimumWidth, requested))])
        }
    }

    static func groups(_ tiles: [Legacy], width: CGFloat, geometry: SessionTileGridGeometry) -> [[Int]] {
        guard !tiles.isEmpty else { return [] }
        let available = geometry.capacity(width: width)
        let capacity = tiles.count == 4 && available >= 2 && tiles.allSatisfy { $0 == .standard } ? 2 : available
        let budget = capacity * Legacy.standard.widthWeight
        var result: [[Int]] = []
        var current: [Int] = []
        var currentWeight = 0
        for index in tiles.indices {
            let weight = min(tiles[index].widthWeight, budget)
            if !current.isEmpty, current.count >= capacity || currentWeight + weight > budget {
                result.append(current)
                current = []
                currentWeight = 0
            }
            current.append(index)
            currentWeight += weight
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    /// The legacy row height: the tallest level of the row, or the arranged fill height.
    static func height(of row: [Int], _ tiles: [Legacy], geometry: SessionTileGridGeometry) -> CGFloat {
        geometry.fillRowHeight ?? row.map {
            geometry.minimumHeight + CGFloat(max(tiles[$0].heightLevel, 1) - 1) * SessionTileLayout.heightStep
        }.max() ?? geometry.minimumHeight
    }
}

extension SessionTileLegacyLayout {
    /// Gives every tile the weight builds before format 2 read, so that those builds group the same
    /// rows: each row's weights add up to exactly their budget of two per column, so the next tile
    /// always starts a new row, and split it like the widths shown here. Those builds lay out without
    /// the arranged column limit, which a resize ends.
    static func withCompatibleWeights(
        _ preferences: [SessionTileLayoutPreference],
        rows: [SessionTileGridGeometry.Row],
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> [SessionTileLayoutPreference] {
        let width = geometry.sanitized(width)
        let budget = geometry.free.capacity(width: width) * Legacy.standard.widthWeight
        var result = preferences
        for row in rows {
            // A tile alone in the grid kept free space there: its weight against a full row's budget.
            var weights = preferences.count == 1
                ? [min(max(Int((row.widths[0] / width * CGFloat(budget)).rounded()), 1), budget)]
                : apportioned(row.widths, total: budget)
            // Those builds show four tiles of the standard weight and level two by two; one row of
            // four stays a row there with one weight moved to its neighbor.
            let standardLevels = preferences.allSatisfy {
                $0.compatibleLevel(minimumHeight: geometry.minimumHeight) == Legacy.standard.heightLevel
            }
            if preferences.count == 4, weights == [2, 2, 2, 2], standardLevels {
                weights = [3, 2, 2, 1]
            }
            for (offset, index) in row.indices.enumerated() {
                result[index].setCompatibleWeight(weights[offset])
            }
        }
        return result
    }

    /// Whole numbers in proportion to `widths` that add up to `total`, none below one: every part
    /// gets its whole share, the largest remainders get the rest.
    static func apportioned(_ widths: [CGFloat], total: Int) -> [Int] {
        guard !widths.isEmpty else { return [] }
        let sum = widths.reduce(0, +)
        let exact = widths.map { sum > 0 ? $0 / sum * CGFloat(total) : CGFloat(total) / CGFloat(widths.count) }
        var weights = exact.map { max(1, Int($0.rounded(.down))) }
        var missing = total - weights.reduce(0, +)
        while missing != 0 {
            let remainder = { (index: Int) in exact[index] - CGFloat(weights[index]) }
            let pick = missing > 0
                ? weights.indices.max { remainder($0) < remainder($1) }
                : weights.indices.filter { weights[$0] > 1 }.min { remainder($0) < remainder($1) }
            guard let pick else { break }
            weights[pick] += missing > 0 ? 1 : -1
            missing += missing > 0 ? -1 : 1
        }
        return weights
    }
}
