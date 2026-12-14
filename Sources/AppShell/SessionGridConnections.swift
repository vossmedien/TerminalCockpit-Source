import CoreDomain
import CoreGraphics
import DesignSystem
import SwiftUI

/// Bounds belong to the rendered tiles, including layout animation and viewport changes.
struct SessionGridTileAnchors: PreferenceKey {
    static var defaultValue: [SessionID: Anchor<CGRect>] {
        [:]
    }

    static func reduce(value: inout [SessionID: Anchor<CGRect>], nextValue: () -> [SessionID: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

/// Routes exact session relationships through row gaps and the grid's outside gutter.
struct SessionGridConnections: View {
    let frames: [SessionID: CGRect]
    let highlighted: SessionID?
    let spacing: CGFloat
    @Environment(\.sessionConnections) private var navigation

    var body: some View {
        Canvas { context, _ in
            for source in frames.keys.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
                for peer in navigation.projection.connections(for: source) {
                    guard source.rawValue.uuidString < peer.peerID.rawValue.uuidString,
                          let start = frames[source], let end = frames[peer.peerID] else { continue }
                    let points = Self.route(from: start, to: end, spacing: spacing)
                    var path = Path()
                    path.addLines(points)
                    let emphasized = source == highlighted || peer.peerID == highlighted
                    context.stroke(
                        path,
                        with: .color(CockpitSignal.info.opacity(emphasized ? 0.9 : 0.4)),
                        lineWidth: emphasized ? 2 : 1,
                    )
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true) // The existing connection strip provides navigation and AX labels.
    }

    nonisolated static func route(from start: CGRect, to end: CGRect, spacing: CGFloat) -> [CGPoint] {
        let gap = spacing / 2
        let first = CGPoint(x: start.midX, y: start.minY)
        let last = CGPoint(x: end.midX, y: end.minY)
        let aboveFirst = CGPoint(x: first.x, y: first.y - gap)
        let aboveLast = CGPoint(x: last.x, y: last.y - gap)
        if abs(start.minY - end.minY) < 0.5 {
            return [first, aboveFirst, aboveLast, last]
        }
        // Rows share a height. Their top gaps and this gutter cannot cross a terminal's interior.
        return [
            first,
            aboveFirst,
            CGPoint(x: -gap, y: aboveFirst.y),
            CGPoint(x: -gap, y: aboveLast.y),
            aboveLast,
            last,
        ]
    }
}
