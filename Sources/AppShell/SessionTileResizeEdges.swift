import CoreGraphics

/// The edges of a tile that can follow the pointer where it sits in the grid.
struct SessionTileResizeEdges: OptionSet, Sendable {
    let rawValue: Int

    static let leading = Self(rawValue: 1 << 0)
    static let trailing = Self(rawValue: 1 << 1)
    static let top = Self(rawValue: 1 << 2)
    static let bottom = Self(rawValue: 1 << 3)
    static let all: Self = [.leading, .trailing, .top, .bottom]
}

extension SessionTileResizing {
    /// The edges of every tile that can follow the pointer. A row always spans the grid, so the
    /// first tile's leading edge and the last tile's trailing edge stay put, and so does the first
    /// row's top edge; a tile alone in its row can still be made narrower from its trailing edge.
    static func movableEdges(
        _ preferences: [SessionTileLayoutPreference],
        width: CGFloat,
        geometry: SessionTileGridGeometry,
    ) -> [SessionTileResizeEdges] {
        var result = Array(repeating: SessionTileResizeEdges.all, count: preferences.count)
        for (rowIndex, row) in geometry.rows(preferences, width: width).enumerated() {
            for (position, index) in row.indices.enumerated() {
                var edges: SessionTileResizeEdges = .bottom
                if rowIndex > 0 {
                    edges.insert(.top)
                }
                if position > 0 {
                    edges.insert(.leading)
                }
                if position < row.indices.count - 1 || row.indices.count == 1 {
                    edges.insert(.trailing)
                }
                result[index] = edges
            }
        }
        return result
    }
}
