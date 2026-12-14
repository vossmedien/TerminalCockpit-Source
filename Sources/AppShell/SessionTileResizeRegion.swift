import AppKit
import CockpitInboxFeature
import CoreDomain
import ReleaseChannelFeature
import SwiftUI

enum SessionTileResizeDirection: CaseIterable, Sendable {
    case leading
    case trailing
    case top
    case bottom
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    var isHorizontal: Bool {
        self == .leading || self == .trailing
    }

    /// The pointer's movement as growth of the tile: dragging a leading or top edge outwards grows it too.
    func adjustedTranslation(_ translation: CGSize) -> CGSize {
        CGSize(
            width: translation.width * horizontalMultiplier,
            height: translation.height * verticalMultiplier,
        )
    }

    /// Neighbors on the dragged edge's side give up or take width first.
    var side: SessionTileResizing.Side {
        horizontalMultiplier < 0 ? .leading : .trailing
    }

    var fromTop: Bool {
        verticalMultiplier < 0
    }

    /// This direction limited to the edges that can follow the pointer: a corner whose horizontal
    /// edge cannot move resizes only vertically, and the reverse; nil when neither edge can move.
    func restricted(to edges: SessionTileResizeEdges) -> Self? {
        let horizontal = horizontalEdge.flatMap { edges.contains($0) ? $0 : nil }
        let vertical = verticalEdge.flatMap { edges.contains($0) ? $0 : nil }
        guard horizontal != nil || vertical != nil else { return nil }
        return Self.allCases.first { $0.horizontalEdge == horizontal && $0.verticalEdge == vertical }
    }

    private var horizontalEdge: SessionTileResizeEdges? {
        switch horizontalMultiplier {
        case ..<0: .leading
        case 0: nil
        default: .trailing
        }
    }

    private var verticalEdge: SessionTileResizeEdges? {
        switch verticalMultiplier {
        case ..<0: .top
        case 0: nil
        default: .bottom
        }
    }

    var cursor: NSCursor {
        NSCursor.frameResize(position: cursorPosition, directions: .all)
    }

    private var horizontalMultiplier: CGFloat {
        switch self {
        case .leading, .topLeading, .bottomLeading: -1
        case .trailing, .topTrailing, .bottomTrailing: 1
        case .top, .bottom: 0
        }
    }

    private var verticalMultiplier: CGFloat {
        switch self {
        case .top, .topLeading, .topTrailing: -1
        case .bottom, .bottomLeading, .bottomTrailing: 1
        case .leading, .trailing: 0
        }
    }

    private var cursorPosition: NSCursor.FrameResizePosition {
        switch self {
        case .leading: .leading(relativeTo: .leftToRight)
        case .trailing: .trailing(relativeTo: .leftToRight)
        case .top: .top
        case .bottom: .bottom
        case .topLeading: .topLeading(relativeTo: .leftToRight)
        case .topTrailing: .topTrailing(relativeTo: .leftToRight)
        case .bottomLeading: .bottomLeading(relativeTo: .leftToRight)
        case .bottomTrailing: .bottomTrailing(relativeTo: .leftToRight)
        }
    }
}

/// An edge or corner of a tile that resizes it. While dragging, only the grid's preview follows the
/// pointer; the layout changes once on release, so terminals are not reflowed at every step.
struct SessionTileResizeRegion: View {
    let sessionID: SessionID
    let direction: SessionTileResizeDirection

    @Environment(\.sessionTileResizeHandler) private var handler
    @GestureState private var isDragging = false
    @State private var isHovered = false

    var body: some View {
        Color.clear
            .contentShape(.rect)
            .gesture(resizeGesture)
            .onHover { hovered in
                isHovered = hovered
                updateCursor()
            }
            .onChange(of: isDragging) { _, dragging in
                // A drag the system cancels never reaches `onEnded`; its preview must not stay behind.
                if !dragging {
                    handler?.cancelled(sessionID)
                    updateCursor()
                }
            }
            .onDisappear {
                // Neither callback runs once the tile leaves the grid mid-drag, e.g. under a filter.
                handler?.cancelled(sessionID)
                if isHovered {
                    NSCursor.arrow.set()
                }
            }
    }

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($isDragging) { _, dragging, _ in dragging = true }
            .onChanged { value in
                direction.cursor.set()
                handler?.changed(sessionID, direction, value.translation)
            }
            .onEnded { value in
                handler?.ended(sessionID, direction, value.translation)
            }
    }

    private func updateCursor() {
        if isHovered || isDragging {
            direction.cursor.set()
        } else {
            NSCursor.arrow.set()
        }
    }
}

/// How a tile's edges and keyboard steps reach the grid, which knows every tile's size.
struct SessionTileResizeHandler {
    enum Step: CaseIterable {
        case wider
        case narrower
        case taller
        case shorter
        case standard
    }

    let changed: @MainActor (SessionID, SessionTileResizeDirection, CGSize) -> Void
    let ended: @MainActor (SessionID, SessionTileResizeDirection, CGSize) -> Void
    let cancelled: @MainActor (SessionID) -> Void
    let step: @MainActor (SessionID, Step) -> Void
}

extension EnvironmentValues {
    @Entry var sessionTileResizeHandler: SessionTileResizeHandler?
    /// The edges of the tile in this environment that can follow the pointer.
    @Entry var sessionTileResizeEdges = SessionTileResizeEdges.all
}
