import DesignSystem
import SwiftUI

private struct SessionTilePreferenceLayoutKey: LayoutValueKey {
    static let defaultValue = SessionTileLayoutPreference.standard
}

extension View {
    func sessionTileLayoutPreference(_ preference: SessionTileLayoutPreference) -> some View {
        layoutValue(key: SessionTilePreferenceLayoutKey.self, value: preference)
    }
}

/// Places the grid's tiles where `SessionTileGridGeometry` puts them.
struct SnappingSessionTileLayout: Layout {
    let geometry: SessionTileGridGeometry

    struct Cache {
        var width: CGFloat?
        var geometry: SessionTileGridGeometry?
        var preferences: [SessionTileLayoutPreference] = []
        var rows: [SessionTileGridGeometry.Row] = []
    }

    func makeCache(subviews _: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_: inout Cache, subviews _: Subviews) {
        // cachedRows checks width, geometry and every layout preference before reuse.
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache,
    ) -> CGSize {
        let width = geometry.sanitized(proposal.width)
        let rows = cachedRows(subviews: subviews, width: width, cache: &cache)
        return CGSize(width: width, height: geometry.contentHeight(of: rows))
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache,
    ) {
        var y = bounds.minY
        for row in cachedRows(subviews: subviews, width: bounds.width, cache: &cache) {
            var x = bounds.minX
            for (offset, index) in row.indices.enumerated() {
                let width = row.widths[offset]
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: row.height),
                )
                x += width + geometry.spacing
            }
            y += row.height + geometry.spacing
        }
    }

    private func cachedRows(
        subviews: Subviews,
        width: CGFloat,
        cache: inout Cache,
    ) -> [SessionTileGridGeometry.Row] {
        let width = geometry.sanitized(width)
        let preferences = subviews.map { $0[SessionTilePreferenceLayoutKey.self] }
        if cache.width == width, cache.geometry == geometry, cache.preferences == preferences {
            return cache.rows
        }
        let rows = geometry.rows(preferences, width: width)
        cache = Cache(width: width, geometry: geometry, preferences: preferences, rows: rows)
        return rows
    }
}
