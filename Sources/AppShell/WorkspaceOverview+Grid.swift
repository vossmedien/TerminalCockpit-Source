import AppKit
import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SessionFeature
import SwiftUI
import UsageFeature

extension WorkspaceOverview {
    var recentSessionList: some View {
        LazyVStack(spacing: CockpitSpacing.small) {
            ForEach(gridSessions) { session in
                EquatableRecentSessionRow(
                    session: session,
                    runtime: runtimeStore.runtime(for: session.id),
                    reference: sessionCatalog.reference(for: session),
                    usageState: usageController.state(for: session.accountID),
                    open: {
                        select(session)
                        focus(session)
                    },
                )
                .equatable()
            }
        }
    }

    func sessionGrid(viewportSize: CGSize) -> some View {
        tileLayoutGrid(viewportSize: viewportSize)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                guard abs(gridWidth - width) > 0.5 else { return }
                gridWidth = width // first: a continuing drag plans again on the new width
                invalidateGridPreviews()
                arrangeNewSessionsIfReady()
            }
            .task(id: creationArrangement.pending(in: gridViewKey)) {
                await Task.yield() // Coalesce placements committed in the same UI transaction.
                guard !Task.isCancelled else { return }
                arrangeNewSessionsIfReady()
            }
            .onChange(of: headerHeight) { _, _ in arrangeNewSessionsIfReady() }
            .onChange(of: viewportSize) { _, _ in arrangeNewSessionsIfReady() }
            .onChange(of: gridGeometry) { _, _ in invalidateGridPreviews() }
            .onChange(of: tilePreferences) { _, _ in invalidateGridPreviews() }
            .animation(.smooth, value: minimumLines)
            .animation(.smooth, value: terminalFontSize)
            .coordinateSpace(.named(SessionTileMoveHandler.coordinateSpace))
            .onGeometryChange(for: CGPoint.self) { $0.frame(in: .named(WorkspaceScrollCoordinate.name)).origin
            } action: {
                if abs(gridScroll.gridOrigin.x - $0.x) > 0.5 || abs(gridScroll.gridOrigin.y - $0.y) > 0.5 {
                    gridScroll.gridOrigin = $0
                }
            }
            .environment(\.sessionTileMoveHandler, tileMoveHandler)
            .environment(\.sessionTileResizeHandler, tileResizeHandler)
            .background { tileMoveShortcuts }
    }

    private func tileLayoutGrid(viewportSize: CGSize) -> some View {
        let edges = tileResizeEdges
        return SnappingSessionTileLayout(geometry: gridGeometry) {
            ForEach(gridSessions) { session in
                tileSlot(session, viewportSize: viewportSize)
                    .environment(\.sessionTileResizeEdges, edges[session.id] ?? .all)
                    .modifier(SessionTileMovable(sessionID: session.id, model: dragModel, scroll: gridScroll))
                    .anchorPreference(key: SessionGridTileAnchors.self, value: .bounds) { [session.id: $0] }
                    // Layout values belong to the grid's direct subview, outside the tile's
                    // accessibility and movement wrappers; nested values do not reach this Layout.
                    .sessionTileLayoutPreference(tileLayouts[session.id.rawValue] ?? .standard)
            }
        }
        .overlayPreferenceValue(SessionGridTileAnchors.self, alignment: .topLeading) { anchors in
            renderedGridConnections(anchors)
        }
        .overlay(alignment: .topLeading) { tileResizePreview }
        .overlay(alignment: .topLeading) { SessionTileMovePreview(model: dragModel) }
    }

    private func tileSlot(_ session: WorkspaceSession, viewportSize: CGSize) -> some View {
        SessionGridTileSlot(
            viewportSize: viewportSize,
            pinned: selectedSessionID == session.id.rawValue,
            drag: dragModel,
            sessionID: session.id,
            resize: tileResize,
            label: "\(session.project), \(session.session)",
            reveal: { select(session); reveal(session.id) },
            content: { sessionTile(session, viewportSize: viewportSize) },
        )
    }

    private func renderedGridConnections(_ anchors: [SessionID: Anchor<CGRect>]) -> some View {
        let resized = tileResize.active.map { active in
            Dictionary(zip(gridSessions.map(\.id), active.plan.frames)) { first, _ in first }
        }
        return GeometryReader { proxy in
            SessionGridConnectionsOverlay(
                model: dragModel, rendered: anchors.mapValues { proxy[$0] }, resized: resized,
                selected: selectedSessionID.map(SessionID.init(rawValue:)),
            )
        }
        .allowsHitTesting(false)
    }

    private func sessionTile(_ session: WorkspaceSession, viewportSize: CGSize) -> some View {
        SessionTile(
            session: session,
            runtime: runtimeStore.runtime(for: session.id),
            sessionCatalog: sessionCatalog,
            usageState: usageController.state(for: session.accountID),
            sessionActions: sessionActions(session),
            projects: projects,
            viewportSize: viewportSize,
            isSelected: selectedSessionID == session.id.rawValue,
            select: { select(session) },
            focus: { focus(session) },
            switchSession: { switchSession(session) },
            interrupt: { interrupt(session) },
        )
        .equatable()
        // The region's provider reads each session's own row (TC#79): a tile and its header wake only
        // for their own status, without a per-tile snapshot of the window-wide statuses.
    }

    func visibleGridChanged(_ ids: [SessionID]) {
        invalidateGridPreviews()
        arrangeNewSessionsIfReady()
        gridScroll.tileFrames = gridScroll.tileFrames.filter { ids.contains($0.key) }
    }

    /// A resize preview belongs to its original identities and geometry, not the next layout. A tile
    /// drag continues over a changed grid (a session started or ended, the window resized): its
    /// destination is planned again on the new layout; only its own tile leaving the grid ends it.
    func invalidateGridPreviews() {
        tileResize.active = nil
        guard var drag = dragModel.current else { return }
        guard gridSessions.contains(where: { $0.id == drag.source }) else {
            dragModel.update(nil)
            return
        }
        if let place = visibleTileFrames[drag.source] {
            dragModel.rebase(to: place)
            drag.translation = liftedTranslation()
        }
        updateDestination(&drag, split: Self.splitsTarget(NSEvent.modifierFlags))
        dragModel.update(drag)
        followEdge(drag.source, restart: true)
    }
}

/// Keeps every layout slot and its measurements, without building offscreen terminal/header trees.
private struct SessionGridTileSlot<Content: View>: View {
    let viewportSize: CGSize
    let pinned: Bool
    /// A dragged tile stays loaded wherever it moves; read here, not by the grid.
    let drag: SessionTileDragModel
    let sessionID: SessionID
    let resize: SessionTileResizeModel
    let label: String
    let reveal: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var isNearViewport = false

    var body: some View {
        ZStack {
            if isNearViewport || pinned || drag.source == sessionID || resize.active?.source == sessionID {
                content()
            } else if NSWorkspace.shared.isVoiceOverEnabled {
                // VoiceOver can reveal an unloaded session; its live controls then become available.
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: label))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { reveal() }
            } else {
                // The grid can retain hundreds of unloaded slots. Keeping those slots in every
                // AX tree makes a normal window inspection walk every hidden session, although
                // neither its controls nor its terminal are present. VoiceOver keeps the reveal
                // action above; ordinary accessibility clients see the rendered viewport only.
                Color.clear
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { [viewportSize] proxy in
            // Half a viewport of runway avoids attachment churn at the visible edge. Only this
            // slot's Bool changes; scrolling does not publish pixel offsets through the whole grid.
            TerminalViewportVisibility.isNear(
                frame: proxy.frame(in: .named(WorkspaceScrollCoordinate.name)),
                viewportSize: viewportSize,
            )
        } action: { near in
            if isNearViewport != near {
                isNearViewport = near
            }
        }
    }
}

private struct EquatableRecentSessionRow: View, Equatable {
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?
    let reference: ProjectSessionReference?
    let usageState: AccountUsageState?
    let open: () -> Void

    var body: some View {
        RecentSessionRow(
            session: session, runtime: runtime, reference: reference, usageState: usageState, open: open,
        )
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.session == rhs.session && lhs.runtime === rhs.runtime
                && lhs.reference == rhs.reference && lhs.usageState == rhs.usageState
        }
    }
}
