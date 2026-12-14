import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Observation
import SwiftUI

/// The tile drag in flight and the hovered tile, outside the grid's own state. As the grid's
/// `@State`, every pointer move and every hover change re-evaluated the whole grid body: all tiles,
/// their actions and equality checks, 49 tiles per drag event. Its readers are small now: the
/// dragged tile's lift, the target outline, the preview and the connection overlay.
@MainActor
@Observable
final class SessionTileDragModel {
    /// The dragged tile, from its first move to its release.
    private(set) var source: SessionID?
    /// How far the dragged tile moved, scrolling included; only the dragged tile reads it.
    private(set) var translation: CGSize = .zero
    /// The highlighted target; set only while releasing would change the grid.
    private(set) var slot: SessionTileDropSlot?
    /// The previewed result; releasing applies exactly this plan.
    private(set) var plan: SessionTileMovePlan?
    /// Where the dragged tile sat when the drag began: the placeholder until a destination shows.
    private(set) var origin: CGRect?
    var hovered: SessionID?

    /// The drag as the handlers plan it; drawing reads the fields above.
    @ObservationIgnored private(set) var current: SessionTileDrag?
    /// The last gesture value, in grid coordinates, and the scroll offset it was measured at: a
    /// resting pointer sends no events while the grid scrolls under it.
    @ObservationIgnored var rawTranslation: CGSize = .zero
    /// Where this gesture began: a new gesture of the same tile (a re-grab right after a cancel)
    /// starts a new drag instead of continuing the old one's offsets.
    @ObservationIgnored var startLocation: CGPoint?
    @ObservationIgnored var location: CGPoint = .zero
    @ObservationIgnored var offsetAtEvent: CGFloat = 0
    /// The pointer in the scroll view's visible coordinates, for the edge autoscroll.
    @ObservationIgnored var pointerVisibleY: CGFloat = 0
    /// When the last gesture event arrived: a late cancel must not end a drag begun after it.
    @ObservationIgnored var lastEventAt = ContinuousClock.now
    /// The running edge scroll; a new run (fresh grid) retires the older one.
    @ObservationIgnored var edgeScrollRun = 0
    @ObservationIgnored var edgeScrolling = false

    /// The dragged tile's place moved (an earlier session closed): the lift and the placeholder are
    /// measured from the new place, so the tile stays under the pointer.
    func rebase(to frame: CGRect) {
        guard let old = origin, old != frame else { return }
        placeShift.width += old.minX - frame.minX
        placeShift.height += old.minY - frame.minY
        origin = frame
    }

    /// How far the dragged tile's own place moved since the drag began; added to every lift.
    @ObservationIgnored var placeShift: CGSize = .zero

    /// Publishes only what changed, so a move that keeps the target wakes only the dragged tile.
    func update(_ drag: SessionTileDrag?, origin start: CGRect? = nil) {
        current = drag
        if source != drag?.source {
            source = drag?.source
            origin = drag == nil ? nil : start
        } else if let start, origin != start {
            origin = start // a new gesture of the same tile
        }
        let lift = drag?.translation ?? .zero
        if translation != lift {
            translation = lift
        }
        if slot != drag?.slot {
            slot = drag?.slot
        }
        if plan != drag?.plan {
            plan = drag?.plan
        }
    }
}

/// Measures the tile, lifts it while dragged and outlines it as the drop target.
struct SessionTileMovable: ViewModifier {
    let sessionID: SessionID
    let model: SessionTileDragModel
    let scroll: SessionGridScrollState

    func body(content: Content) -> some View {
        let isDragged = model.source == sessionID
        let isTarget = model.slot?.target == sessionID
        return content
            .onHover { hovering in
                if hovering {
                    model.hovered = sessionID
                } else if model.hovered == sessionID {
                    model.hovered = nil
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(SessionTileMoveHandler.coordinateSpace))
            } action: {
                scroll.tileFrames[sessionID] = $0
            }
            .overlay {
                if isTarget {
                    RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                        .strokeBorder(CockpitSignal.info, lineWidth: 3)
                        .transition(.opacity)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .offset(isDragged ? model.translation : .zero)
            .scaleEffect(isDragged ? 1.02 : 1)
            .shadow(color: .black.opacity(isDragged ? 0.3 : 0), radius: isDragged ? 16 : 0, y: isDragged ? 8 : 0)
            .zIndex(isDragged ? 1 : 0)
            .animation(.smooth(duration: 0.15), value: isTarget)
    }
}

/// Where the dragged tile lands: at once its own place as a placeholder, then the whole previewed
/// grid with the landing place filled.
struct SessionTileMovePreview: View {
    let model: SessionTileDragModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let plan = model.plan {
                ForEach(plan.order, id: \.self) { id in
                    if let frame = plan.frames[id] {
                        outline(frame, landing: id == model.source)
                    }
                }
            } else if model.source != nil, let origin = model.origin {
                outline(origin, landing: true)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func outline(_ frame: CGRect, landing: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: CockpitRadius.tile)
                .fill(CockpitSignal.info.opacity(landing ? 0.14 : 0))
            RoundedRectangle(cornerRadius: CockpitRadius.tile)
                .strokeBorder(
                    CockpitSignal.info.opacity(landing ? 0.9 : 0.6),
                    style: StrokeStyle(lineWidth: landing ? 3 : 2, dash: [6, 4]),
                )
        }
        .frame(width: frame.width, height: frame.height)
        .offset(x: frame.minX, y: frame.minY)
    }
}

/// The connection lines between tiles; they follow a previewed move and the hovered tile.
struct SessionGridConnectionsOverlay: View {
    let model: SessionTileDragModel
    let rendered: [SessionID: CGRect]
    let resized: [SessionID: CGRect]?
    let selected: SessionID?

    var body: some View {
        SessionGridConnections(
            frames: model.plan?.frames ?? resized ?? rendered,
            highlighted: model.hovered ?? selected,
            spacing: CockpitSpacing.medium,
        )
    }
}
