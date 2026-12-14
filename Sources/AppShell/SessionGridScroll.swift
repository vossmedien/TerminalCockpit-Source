import CoreDomain
import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// Where the grid is scrolled, and the measurements gesture handlers read.
@MainActor
@Observable
final class SessionGridScrollState {
    var position = ScrollPosition()
    /// Scroll measurements are used by gesture handlers, not by the tile layout. Publishing
    /// every pixel change would invalidate the whole grid during ordinary scrolling.
    @ObservationIgnored var offset: CGFloat = 0
    /// The grid's top-left corner in the scroll view's visible coordinates.
    @ObservationIgnored var gridOrigin: CGPoint = .zero
    /// Hit testing and reveal actions read these measurements; drawing does not depend on them.
    @ObservationIgnored var tileFrames: [SessionID: CGRect] = [:]
}

/// What one view returns to once the session focused from it is left.
struct SessionGridReturnSnapshot: Equatable {
    /// Nil when no grid of this view was on screen, as when focusing from the canvas.
    var offset: CGFloat?
    var selectedSessionID: UUID?
}

/// The grid leaves the view hierarchy while a session is focused and takes its scroll state along,
/// so each window's root keeps what the grid returns to, per view: an offset never wanders between
/// projects. Nothing here is observed; it is read on focus changes only.
@MainActor
final class SessionGridReturnStore {
    private var mounted: (scroll: SessionGridScrollState, view: SidebarDestination)?
    /// The selection the window last rendered. A double click selects and focuses in one event, so
    /// the live selection is already the focused tile when the snapshot is taken.
    private var committedSelection: UUID?
    private var entered: (view: SidebarDestination, snapshot: SessionGridReturnSnapshot)?
    private var returningOffsets: [SidebarDestination: CGFloat] = [:]

    func gridShown(_ scroll: SessionGridScrollState, view: SidebarDestination) {
        mounted = (scroll, view)
    }

    func gridHidden(_ scroll: SessionGridScrollState) {
        if mounted?.scroll === scroll {
            mounted = nil
        }
    }

    func selectionCommitted(_ id: UUID?) {
        committedSelection = id
    }

    /// Switching between focused sessions keeps the snapshot of the grid that was left first.
    func enterFocus(in view: SidebarDestination) {
        guard entered == nil else { return }
        let offset = mounted.flatMap { $0.view == view ? $0.scroll.offset : nil }
        entered = (view, SessionGridReturnSnapshot(offset: offset, selectedSessionID: committedSelection))
    }

    /// The snapshot to return to in `view`, or nil when focus ends in another view. That view's
    /// selection stands, while the offset still waits for the grid it was taken from.
    func leaveFocus(in view: SidebarDestination) -> SessionGridReturnSnapshot? {
        guard let entered else { return nil }
        self.entered = nil
        if let offset = entered.snapshot.offset {
            returningOffsets[entered.view] = offset
        }
        return entered.view == view ? entered.snapshot : nil
    }

    func takeReturningOffset(for view: SidebarDestination) -> CGFloat? {
        returningOffsets.removeValue(forKey: view)
    }
}

extension EnvironmentValues {
    @Entry var sessionGridReturn: SessionGridReturnStore?
}

/// Reports the grid to its window's return store and scrolls it back to a waiting offset.
struct SessionGridReturnTracking: ViewModifier {
    /// The grid's height settles over a few layout passes, and an earlier scroll stops at the old end.
    private static let settlingAttempts = 8

    let store: SessionGridReturnStore?
    let scroll: SessionGridScrollState
    let view: SidebarDestination

    func body(content: Content) -> some View {
        content
            .task(id: view) { await showGrid() }
            .onDisappear { store?.gridHidden(scroll) }
    }

    private func showGrid() async {
        store?.gridShown(scroll, view: view)
        guard let offset = store?.takeReturningOffset(for: view) else { return }
        for _ in 0 ..< Self.settlingAttempts {
            scroll.position.scrollTo(y: offset)
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled, abs(scroll.offset - offset) > 1 else { return }
        }
    }
}

/// Scrolling decisions for a grid taller than its window, independent of any view.
enum SessionGridScroll {
    static let edge: CGFloat = 64
    static let step: CGFloat = 24

    /// While a tile is dragged near the top or bottom edge, the grid scrolls towards it; the
    /// closer to the edge, the faster.
    static func autoscroll(pointerY: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        guard viewportHeight > edge * 2 else { return 0 }
        if pointerY < edge {
            return -step * min(1, (edge - pointerY) / edge + 0.25)
        }
        if pointerY > viewportHeight - edge {
            return step * min(1, (pointerY - (viewportHeight - edge)) / edge + 0.25)
        }
        return 0
    }

    /// The selection after leaving focus: the one from before, unless that tile has left the view
    /// or the history is open, whose target is the selection.
    static func returningSelection(previous: UUID?, current: UUID?, visible: [UUID], historyShown: Bool) -> UUID? {
        guard !historyShown else { return current }
        guard let previous, !visible.contains(previous) else { return previous }
        return current
    }

    /// The offset that brings a tile fully into view with a small margin, or nil if it is visible.
    /// A tile taller than the window shows its top.
    static func reveal(
        tile: CGRect, viewportHeight: CGFloat, offset: CGFloat, topInset: CGFloat = 0, margin: CGFloat = 16,
    ) -> CGFloat? {
        let top = topInset + margin
        let bottom = viewportHeight - margin
        if tile.minY < top || tile.height > bottom - top {
            return max(0, offset + tile.minY - top)
        }
        if tile.maxY > bottom {
            return max(0, offset + tile.maxY - bottom)
        }
        return nil
    }
}

/// How many terminal lines each grid tile shows at least; more tiles then make the grid scroll.
struct GridMinimumLinesSetting: View {
    @AppStorage(SessionTileLayout.minimumLinesKey) private var lines = SessionTileLayout.defaultMinimumLines

    var body: some View {
        HStack {
            Text(String(localized: "Mindesthöhe der Kacheln", bundle: .main))
            Spacer()
            Stepper(value: $lines, in: SessionTileLayout.fewestMinimumLines ... 60, step: 2) {
                Text(String(localized: "\(lines) Terminalzeilen", bundle: .main)).monospacedDigit()
            }
            .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(String(
            localized: "Mehr Zeilen machen jede Kachel höher; passen nicht alle ins Fenster, scrollt das Raster",
            bundle: .main,
        ))
    }
}
