import CoreGraphics
import DesignSystem

/// Where every grid tile goes at a given width. The layout, the resize preview and the resize result
/// all use this one computation, so a preview is exactly the frame the tile gets.
///
/// Tiles fill rows in order. A tile with a width share takes that share of the row; automatic tiles
/// share what is left equally. A row of several tiles always ends at the row's end. A tile alone in
/// its row fills it, unless it is the only tile or the user sized it alone (`endsRow`); then it keeps
/// its own width. Rows are as tall as their tallest tile.
struct SessionTileGridGeometry: Equatable {
    struct Row: Equatable {
        let indices: [Int]
        let widths: [CGFloat]
        let height: CGFloat
    }

    static let tolerance: CGFloat = 0.000_001

    var spacing: CGFloat
    /// Set by "arrange automatically": at most this many tiles per row.
    var columnLimit: Int?
    /// Arranged grids fill the visible height exactly.
    var fillRowHeight: CGFloat?
    var minimumHeight: CGFloat
    var minimumWidth = SessionTileLayout.minimumWidth

    init(
        spacing: CGFloat,
        columnLimit: Int? = nil,
        fillRowHeight: CGFloat? = nil,
        minimumHeight: CGFloat = SessionTileLayout.minimumHeight,
    ) {
        self.spacing = spacing
        self.columnLimit = columnLimit
        self.fillRowHeight = fillRowHeight
        self.minimumHeight = minimumHeight
    }

    var isArranged: Bool {
        columnLimit != nil || fillRowHeight != nil
    }

    /// The same grid once a manual resize ended the arranged mode.
    var free: Self {
        var free = self
        free.columnLimit = nil
        free.fillRowHeight = nil
        return free
    }

    func sanitized(_ width: CGFloat?) -> CGFloat {
        guard let width, width.isFinite else { return minimumWidth }
        return max(width, minimumWidth)
    }

    /// How many minimum-width tiles fit into a row, bounded by the grid and the arranged columns.
    func capacity(width: CGFloat) -> Int {
        let safeWidth = sanitized(width)
        let fit = Int((safeWidth + spacing) / (minimumWidth + spacing))
        let capacity = min(max(fit, 1), WorkspaceGridLayout.maximumItemsPerRow)
        return columnLimit.map { min(capacity, max($0, 1)) } ?? capacity
    }

    /// Four untouched tiles form a two by two grid instead of one long row.
    func capacity(for preferences: [SessionTileLayoutPreference], width: CGFloat) -> Int {
        let capacity = capacity(width: width)
        guard preferences.count == 4, capacity >= 2, preferences.allSatisfy(\.isAutomatic) else { return capacity }
        return 2
    }

    /// The share of the row a tile `tileWidth` points wide takes, its spacing included.
    func share(of tileWidth: CGFloat, width: CGFloat) -> CGFloat {
        (tileWidth + spacing) / (sanitized(width) + spacing)
    }

    func height(of preference: SessionTileLayoutPreference) -> CGFloat {
        max(preference.height ?? minimumHeight + SessionTileLayout.heightStep, minimumHeight)
    }

    func rows(_ preferences: [SessionTileLayoutPreference], width: CGFloat) -> [Row] {
        guard !preferences.isEmpty else { return [] }
        let width = sanitized(width)
        let preferences = SessionTileLegacyLayout.converted(preferences, width: width, geometry: self)
        let capacity = capacity(for: preferences, width: width)
        return groups(preferences, width: width, capacity: capacity).map { indices in
            Row(
                indices: indices,
                widths: widths(
                    indices.map { preferences[$0] },
                    width: width,
                    solitaryCapacity: preferences.count == 1 ? capacity : nil,
                ),
                height: fillRowHeight ?? indices.map { height(of: preferences[$0]) }.max() ?? minimumHeight,
            )
        }
    }

    /// Every tile's frame, with the grid's top leading corner at the origin.
    func frames(_ preferences: [SessionTileLayoutPreference], width: CGFloat) -> [CGRect] {
        var frames = Array(repeating: CGRect.zero, count: preferences.count)
        var y: CGFloat = 0
        for row in rows(preferences, width: width) {
            var x: CGFloat = 0
            for (offset, index) in row.indices.enumerated() {
                frames[index] = CGRect(x: x, y: y, width: row.widths[offset], height: row.height)
                x += row.widths[offset] + spacing
            }
            y += row.height + spacing
        }
        return frames
    }

    func contentHeight(of rows: [Row]) -> CGFloat {
        rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
    }
}

extension SessionTileGridGeometry {
    private func effectiveShare(_ share: CGFloat, width: CGFloat) -> CGFloat {
        min(max(share, (minimumWidth + spacing) / (width + spacing)), 1)
    }

    /// Automatic tiles count as an even share of a full row while rows are filled.
    private func groups(_ preferences: [SessionTileLayoutPreference], width: CGFloat, capacity: Int) -> [[Int]] {
        var result: [[Int]] = []
        var current: [Int] = []
        var used: CGFloat = 0
        var breaksAfter = false
        for index in preferences.indices {
            let share = preferences[index].widthShare.map { effectiveShare($0, width: width) }
                ?? 1 / CGFloat(capacity)
            if !current.isEmpty, breaksAfter || current.count >= capacity || used + share > 1 + Self.tolerance {
                result.append(current)
                current = []
                used = 0
            }
            current.append(index)
            used += share
            breaksAfter = preferences[index].endsRow
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private func widths(
        _ tiles: [SessionTileLayoutPreference],
        width: CGFloat,
        solitaryCapacity: Int?,
    ) -> [CGFloat] {
        let total = width + spacing
        let effective = tiles.map { $0.widthShare.map { effectiveShare($0, width: width) } }
        if effective.count == 1 {
            // Alone only because the tiles around it changed: fill the row as before.
            guard solitaryCapacity != nil || tiles[0].endsRow else { return [width] }
            // An automatic tile alone in the grid keeps the width it would have in a full row.
            let automatic = solitaryCapacity.map { width / CGFloat($0) } ?? width
            let single = effective[0].map { $0 * total - spacing } ?? automatic
            return [min(max(single, minimumWidth), width)]
        }
        let sized = effective.compactMap(\.self).reduce(0, +)
        let automaticCount = effective.count { $0 == nil }
        guard automaticCount == 0 else {
            let slot = (1 - sized) * total / CGFloat(automaticCount)
            return effective.map { max(($0.map { $0 * total } ?? slot) - spacing, minimumWidth) }
        }
        return effective.map { ($0 ?? 0) / sized * total - spacing }
    }

    /// Splits `total` in proportion to `weights` without giving any part less than `minimum`.
    static func distribute(_ total: CGFloat, proportionalTo weights: [CGFloat], minimum: CGFloat) -> [CGFloat] {
        var result = Array(repeating: CGFloat.zero, count: weights.count)
        var remaining = Set(weights.indices)
        var remainingTotal = total
        while !remaining.isEmpty {
            let weight = remaining.reduce(CGFloat.zero) { $0 + max(weights[$1], 0) }
            let available = remainingTotal
            let count = CGFloat(remaining.count)
            // Parts without weight split evenly.
            let share: (Int) -> CGFloat = { index in
                weight > 0 ? available * max(weights[index], 0) / weight : available / count
            }
            let undersized = remaining.filter { share($0) < minimum }
            guard !undersized.isEmpty else {
                for index in remaining {
                    result[index] = share(index)
                }
                break
            }
            for index in undersized {
                result[index] = minimum
                remainingTotal -= minimum
                remaining.remove(index)
            }
        }
        return result
    }
}
