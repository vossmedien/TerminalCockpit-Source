import CockpitInboxFeature
import CoreDomain
import SwiftUI

/// The edges and corners that resize a tile. Only edges that can follow the pointer are offered, so
/// every edge that shows a resize cursor moves with the drag; a corner whose one edge is fixed by
/// the grid resizes along the other edge only.
struct SessionTileResizeControls: View {
    let sessionID: SessionID

    @Environment(\.sessionTileResizeEdges) private var edges
    @State private var size = CGSize.zero

    var body: some View {
        ZStack {
            edge(.leading, alignment: .leading)
            edge(.trailing, alignment: .trailing)
            edge(.top, alignment: .top)
            edge(.bottom, alignment: .bottom)
            corner(.topLeading, alignment: .topLeading)
            corner(.topTrailing, alignment: .topTrailing)
            corner(.bottomLeading, alignment: .bottomLeading)
            SessionTileResizeHandle(
                sessionID: sessionID,
                size: size,
                direction: SessionTileResizeDirection.bottomTrailing.restricted(to: edges) ?? .bottom,
            )
            .padding(3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
    }

    @ViewBuilder
    private func edge(
        _ direction: SessionTileResizeDirection,
        alignment: Alignment,
    ) -> some View {
        if let movable = direction.restricted(to: edges) {
            SessionTileResizeRegion(sessionID: sessionID, direction: movable)
                .frame(
                    width: direction.isHorizontal ? 8 : nil,
                    height: direction.isHorizontal ? nil : 8,
                )
                .padding(direction.isHorizontal ? .vertical : .horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func corner(
        _ direction: SessionTileResizeDirection,
        alignment: Alignment,
    ) -> some View {
        if let movable = direction.restricted(to: edges) {
            SessionTileResizeRegion(sessionID: sessionID, direction: movable)
                .frame(width: 18, height: 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .accessibilityHidden(true)
        }
    }
}
