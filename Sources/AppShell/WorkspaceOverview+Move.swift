import AppKit
import CoreDomain
import DesignSystem
import SwiftUI

/// A tile being dragged by its header: how far it moved and where it would land.
struct SessionTileDrag: Equatable {
    let source: SessionID
    var translation: CGSize
    /// The pointer in grid coordinates, kept so a modifier change can refresh the preview.
    var location: CGPoint = .zero
    /// The highlighted target; set only while releasing would change the grid.
    var slot: SessionTileDropSlot?
    /// The previewed result; releasing applies exactly this plan.
    var plan: SessionTileMovePlan?
}

extension WorkspaceOverview {
    var tileOrder: [SessionID] {
        sessions.map(\.id)
    }

    var visibleTileFrames: [SessionID: CGRect] {
        // Measured frames follow the lifted tile; hit testing needs its original row instead.
        Dictionary(uniqueKeysWithValues: zip(
            gridSessions.map(\.id), gridGeometry.frames(tilePreferences, width: gridWidth),
        ))
    }

    /// Lets headers and menus move tiles; the new order is kept by the root only once it is saved.
    var tileMoveHandler: SessionTileMoveHandler {
        SessionTileMoveHandler(
            changed: { id, value in dragChanged(id, value) },
            ended: { _, _ in
                // The outlined preview is the contract: release applies it, or nothing.
                let plan = dragModel.current?.plan
                withAnimation(.smooth(duration: 0.25)) {
                    dragModel.update(nil)
                    if let plan {
                        if plan.endsArrangement {
                            setArrangedColumns(0)
                        }
                        reorder(SessionTileMove.merging(plan.order, into: tileOrder))
                        resize(plan.preferences)
                    }
                }
            },
            cancelled: { id, stoppedAt in
                // A cancelled gesture sends no end: put the tile back without a change. A drag of the
                // same tile begun after the stop (a quick re-grab) is not this one.
                guard dragModel.source == id, dragModel.lastEventAt <= stoppedAt else { return }
                withAnimation(.smooth(duration: 0.25)) { dragModel.update(nil) }
            },
            step: { id, step in
                let visible = gridSessions.map(\.id)
                withAnimation(.smooth(duration: 0.25)) {
                    // Reorder first: a failed save then restores the sizes from before this step.
                    reorder(SessionTileMove.order(tileOrder, visible: visible, moving: id, by: step))
                    resize(SessionTileMove.sizes(after: step, of: id, visible: visible, preferences: tilePreferences))
                }
                // The tile's new place is known once the grid has laid it out again.
                Task { @MainActor in reveal(id) }
            },
            canStep: { id, step in SessionTileMove.canMove(gridSessions.map(\.id), id, by: step) },
        )
    }

    private func dragChanged(_ id: SessionID, _ value: DragGesture.Value) {
        // Interaction precedence (ADR 0046): upkeep and status renders wait while a tile moves.
        CockpitInteractionQuiet.noteInteraction()
        let starting = dragModel.source != id || dragModel.startLocation != value.startLocation
        if starting {
            dragModel.startLocation = value.startLocation
            dragModel.placeShift = .zero
        }
        dragModel.lastEventAt = .now
        dragModel.rawTranslation = value.translation
        dragModel.location = value.location
        dragModel.offsetAtEvent = gridScroll.offset
        dragModel.pointerVisibleY = value.location.y + gridScroll.gridOrigin.y
        var drag = SessionTileDrag(source: id, translation: liftedTranslation(), location: value.location)
        updateDestination(&drag, split: Self.splitsTarget(NSEvent.modifierFlags))
        dragModel.update(drag, origin: starting ? visibleTileFrames[id] : nil)
        followEdge(id)
    }

    /// How far the pointer moved over the grid's content: the gesture measures in the grid's own
    /// coordinates, so its translation already holds the scrolling up to the last event; only the
    /// scroll since then (a resting pointer at the edge sends no events) is added. The earlier
    /// version added the whole scroll since the drag began on top, which counted it twice.
    func liftedTranslation() -> CGSize {
        CGSize(
            width: dragModel.rawTranslation.width + dragModel.placeShift.width,
            height: dragModel.rawTranslation.height + dragModel.placeShift.height
                + gridScroll.offset - dragModel.offsetAtEvent,
        )
    }

    static func splitsTarget(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.contains(.shift) || flags.contains(.command)
    }

    /// Pressing or releasing ⇧/⌘ without moving the pointer changes the preview right away.
    func modifiersChanged(split: Bool) {
        guard var drag = dragModel.current else { return }
        updateDestination(&drag, split: split)
        dragModel.update(drag)
    }

    func updateDestination(_ drag: inout SessionTileDrag, split: Bool) {
        let frames = visibleTileFrames
        guard let slot = SessionTileMove.slot(
            at: drag.location, frames: frames, source: drag.source, width: gridWidth,
            spacing: gridGeometry.spacing, minimumWidth: gridGeometry.minimumWidth,
        ), let target = frames[slot.target] else {
            drag.slot = nil
            drag.plan = nil
            return
        }
        drag.plan = SessionTileMove.plan(
            gridSessions.map(\.id), preferences: tilePreferences, source: drag.source, slot: slot,
            drop: ((drag.location.x - target.minX) / target.width, split),
            width: gridWidth, geometry: gridGeometry,
        )
        // A new row has no tile to outline; an impossible drop outlines nothing.
        drag.slot = drag.plan == nil || slot.opensRow ? nil : slot
    }

    /// Scrolls the grid while a dragged tile rests near the window's top or bottom edge. A resting
    /// pointer sends no drag events, so the scroll runs on its own clock until the pointer leaves
    /// the edge or the drag ends, and the preview follows the grid moving under the pointer.
    /// `restart`: a changed grid hands the run to this fresh view value; the old run plans on the
    /// layout it captured and ends at its next step.
    func followEdge(_ id: SessionID, restart: Bool = false) {
        guard restart ? dragModel.edgeScrolling : !dragModel.edgeScrolling, edgeDelta() != 0 else { return }
        dragModel.edgeScrollRun += 1
        let run = dragModel.edgeScrollRun
        dragModel.edgeScrolling = true
        Task { @MainActor in
            defer {
                if dragModel.edgeScrollRun == run {
                    dragModel.edgeScrolling = false
                }
            }
            var stalled = 0
            // Abfrageschleife: Kantenscrollen beim Ziehen, ein Schritt je 16 ms, weil der ruhende Zeiger keine Ereignisse
            // sendet. Grenze: endet mit dem Ziehen, an der Rasterkante oder nach drei Schritten ohne Bewegung.
            while dragModel.source == id, dragModel.edgeScrollRun == run {
                let delta = edgeDelta(), before = gridScroll.offset
                // At the top or after the grid stopped moving (its end): no more scroll writes,
                // each of which re-evaluates the scroll view.
                guard delta != 0, delta > 0 || before > 0, stalled < 3 else { return }
                gridScroll.position.scrollTo(y: max(0, before + delta))
                try? await Task.sleep(for: .milliseconds(16))
                stalled = gridScroll.offset == before ? stalled + 1 : 0
                guard dragModel.source == id, dragModel.edgeScrollRun == run,
                      var drag = dragModel.current else { return }
                CockpitInteractionQuiet.noteInteraction()
                drag.translation = liftedTranslation()
                drag.location = CGPoint(
                    x: dragModel.location.x, y: dragModel.location.y + gridScroll.offset - dragModel.offsetAtEvent,
                )
                updateDestination(&drag, split: Self.splitsTarget(NSEvent.modifierFlags))
                dragModel.update(drag)
            }
        }
    }

    private func edgeDelta() -> CGFloat {
        SessionGridScroll.autoscroll(pointerY: dragModel.pointerVisibleY, viewportHeight: viewportSize.height)
    }

    /// Keeps a tile in view after it was selected or moved, scrolling as little as possible.
    func reveal(_ id: SessionID) {
        guard dragModel.source == nil, let frame = gridScroll.tileFrames[id] else { return }
        let visible = frame.offsetBy(dx: gridScroll.gridOrigin.x, dy: gridScroll.gridOrigin.y)
        guard let offset = SessionGridScroll.reveal(
            tile: visible, viewportHeight: viewportSize.height, offset: gridScroll.offset,
            topInset: WorkspaceGridLayout.toolbarClearance,
        ) else { return }
        withAnimation(.smooth(duration: 0.3)) { gridScroll.position.scrollTo(y: offset) }
    }

    /// ⌥⌘← and ⌥⌘→ move the selected tile one place.
    var tileMoveShortcuts: some View {
        ZStack {
            shortcut(.earlier, key: .leftArrow)
            shortcut(.later, key: .rightArrow)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
        .onModifierKeysChanged(mask: [.shift, .command], initial: false) { _, new in
            modifiersChanged(split: !new.isEmpty)
        }
    }

    private func shortcut(_ step: SessionTileMoveStep, key: KeyEquivalent) -> some View {
        Button(step.title) {
            guard let id = selectedSessionID.map(SessionID.init(rawValue:)) else { return }
            tileMoveHandler.step(id, step)
        }
        .keyboardShortcut(key, modifiers: [.command, .option])
        .disabled(selectedSessionID == nil)
    }
}
