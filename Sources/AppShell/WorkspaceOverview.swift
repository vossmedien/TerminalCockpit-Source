import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

struct WorkspaceOverview: View {
    let destination: SidebarDestination
    let projectName: String?
    let sessions: [WorkspaceSession]
    /// The same project/search/open-tile scope before applying the status filter.
    let statusSessions: [WorkspaceSession]
    let statuses: [SessionID: SessionStatus]
    @Binding var activityFilter: SessionActivitySelection
    let backgroundSessions: [WorkspaceSession]
    let emptyState: WorkspaceEmptyState
    let runtimeStore: WorkspaceSessionRuntimeStore
    let sessionCatalog: WorkspaceSessionCatalogController
    let usageController: UsageOverviewController
    let sessionActions: (WorkspaceSession) -> ProjectSessionActions
    let projects: [PersistedProject]
    let tileLayouts: [UUID: SessionTileLayoutPreference]
    let selectedSessionID: UUID?
    let select: (WorkspaceSession) -> Void
    let focus: (WorkspaceSession) -> Void
    let switchSession: (WorkspaceSession) -> Void
    let interrupt: (WorkspaceSession) -> Void
    let reopen: (WorkspaceSession) -> Void
    let stop: (WorkspaceSession) -> Void
    let reorder: ([SessionID]) -> Void
    let cleanup: (WorkspaceSession) -> Void
    let cleanupStopped: ([WorkspaceSession]) -> Void
    /// Sets the sizes of several tiles at once, as one resize changes a whole row.
    let resize: ([UUID: SessionTileLayoutPreference]) -> Void
    let performEmptyStateAction: (WorkspaceEmptyStateAction) -> Void

    var arrange: (([WorkspaceSession], SessionTileLayoutPreference) -> Void)?
    var newSession: NewSessionActions?
    /// Project coordination belongs beside the project identity, never among terminal tiles.
    var projectLeadHeader: AnyView?
    var prefersSingleRowForThree = false
    /// Root state the tiles' goal controls read through `sessionActions`; part of the equality.
    var goalRevision = 0
    /// Coarse clock for time-based states (goal observations expire after 90 s); part of the equality.
    var refreshEpoch = 0
    let minimized = CockpitMinimizedSessions.shared

    func sessionStatus(_ session: WorkspaceSession) -> SessionStatus {
        statuses[session.id] ?? .checking
    }

    var gridSessions: [WorkspaceSession] {
        sessions.filter { !minimized.contains($0.id) }
    }

    var minimizedSessions: [WorkspaceSession] {
        sessions.filter { minimized.contains($0.id) }
    }

    var minimizedGridInset: CGFloat {
        minimizedSessions.isEmpty ? 0 : minimizedTrayHeight + CockpitSpacing.large
    }

    @Environment(\.sessionConnections) var gridConnectionsNavigation
    @Environment(\.sessionGridReturn) var gridReturn
    /// Drag and hover live in a model of their own: as this view's state they re-evaluated the whole grid.
    @State var dragModel = SessionTileDragModel()
    @State var creationArrangement = SessionGridCreationArrangement.shared
    @State var tileResize = SessionTileResizeModel()
    /// The width the grid lays tiles out in; resize plans use the same width.
    @State var gridWidth: CGFloat = 0
    @State var gridScroll = SessionGridScrollState()
    /// Read so the grid lays itself out again when the tile minimum changes.
    @AppStorage(SessionTileLayout.minimumLinesKey) var minimumLines = SessionTileLayout.defaultMinimumLines
    @AppStorage("cockpit.terminal.font-size") var terminalFontSize = Double(CockpitTypography.defaultTerminalFontSize)
    @AppStorage(SessionGridArrangement.columnsKey) var arrangedColumnsByView = ""
    @State var viewportSize: CGSize = .zero
    @State var headerHeight: CGFloat = 0
    @State var minimizedTrayHeight: CGFloat = 0

    var body: some View {
        GeometryReader { viewport in
            let effectiveSize = viewportSize == .zero ? viewport.size : viewportSize
            scrollView(viewportSize: effectiveSize)
                .onAppear { updateViewportSize(viewport.size) }
                .onChange(of: viewport.size) { _, size in updateViewportSize(size) }
        }
        .background(CockpitColors.window)
        .navigationTitle(presentation.title)
        .accessibilityLabel("Sessionübersicht \(presentation.title)")
        .accessibilityValue(
            "\(sessions.count) sichtbare Sessions, \(backgroundSessions.count) geschlossene Kacheln",
        )
        .onChange(of: gridSessions.map(\.id)) { _, ids in visibleGridChanged(ids) }
    }
}

private extension WorkspaceOverview {
    private func scrollView(viewportSize: CGSize) -> some View {
        ScrollView {
            workspaceContent(viewportSize: viewportSize)
                .padding(.horizontal, CockpitSpacing.large)
                .padding(.top, WorkspaceGridLayout.toolbarClearance)
                .padding(.bottom, CockpitSpacing.xLarge)
        }
        .coordinateSpace(name: WorkspaceScrollCoordinate.name)
        .scrollPosition($gridScroll.position)
        .onScrollGeometryChange(for: CGFloat.self, of: \.contentOffset.y) { _, offset in
            if abs(gridScroll.offset - offset) > 0.5 {
                gridScroll.offset = offset
            }
        }
        .modifier(SessionGridReturnTracking(store: gridReturn, scroll: gridScroll, view: destination))
        .onChange(of: selectedSessionID) { _, id in id.map { reveal(SessionID(rawValue: $0)) } }
    }

    @ViewBuilder
    private func workspaceContent(viewportSize: CGSize) -> some View {
        if sessions.isEmpty, backgroundSessions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                overviewHeader
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .frame(
                minHeight: max(
                    0,
                    viewportSize.height
                        - WorkspaceGridLayout.toolbarClearance
                        - CockpitSpacing.xLarge,
                ),
                alignment: .top,
            )
        } else {
            VStack(alignment: .leading, spacing: CockpitSpacing.large) {
                overviewHeader
                minimizedTraySection
                if sessions.isEmpty {
                    emptyStateView
                } else if !gridSessions.isEmpty, presentation.layout == .recentList {
                    recentSessionList
                } else if !gridSessions.isEmpty {
                    sessionGrid(viewportSize: viewportSize)
                }
                backgroundPanel
            }
        }
    }

    @ViewBuilder
    private var minimizedTraySection: some View {
        if !minimizedSessions.isEmpty {
            MinimizedSessionTray(sessions: minimizedSessions, runtimeStore: runtimeStore) { session in
                withAnimation(.smooth(duration: 0.2)) { minimized.restore(session.id) }
                select(session)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    reveal(session.id)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if abs(minimizedTrayHeight - height) > 0.5 {
                    minimizedTrayHeight = height
                }
            }
        }
    }

    private var overviewHeader: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            WorkspaceOverviewHeader(
                presentation: presentation,
                visibleCount: sessions.count,
                closedCount: backgroundSessions.count,
                activityCounts: SessionActivityFilter.counts(to: statusSessions, status: sessionStatus),
                activityFilter: $activityFilter,
                arrange: canArrange ? { arrangeTiles() } as (() -> Void)? : nil,
                newSession: newSession,
                projectLeadHeader: projectLeadHeader,
            )
            ProjectConnectionStrip(sessions: sessions)
            if let releaseProjectPath {
                ProjectReleaseChannelStrip(projectPath: releaseProjectPath, sessions: statusSessions)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(headerHeight - height) > 0.5 {
                headerHeight = height
            }
        }
    }

    @ViewBuilder
    private var backgroundPanel: some View {
        if !backgroundSessions.isEmpty {
            BackgroundSessionPanel(
                sessions: backgroundSessions,
                runtimeStore: runtimeStore,
                reopen: reopen,
                stop: stop,
                cleanup: cleanup,
                cleanupStopped: cleanupStopped,
                startsExpanded: false,
            )
        }
    }

    private var emptyStateView: some View {
        WorkspaceEmptyStateCard(state: emptyState, perform: performEmptyStateAction)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(emptyState.title)
            .accessibilityValue(AccessibilityPresentation.emptyStateValue(emptyState))
    }
}

private extension WorkspaceOverview {
    /// Only a real project folder has a release channel; chats and aggregate views have none.
    var releaseProjectPath: String? {
        guard case let .project(id) = destination,
              let project = projects.first(where: { $0.id == id }), project.kind == .project else { return nil }
        return project.canonicalPath
    }

    var canArrange: Bool {
        arrange != nil && !gridSessions.isEmpty && presentation.layout != .recentList
    }

    private var presentation: WorkspaceOverviewPresentation {
        WorkspaceOverviewPresentation.resolve(
            destination: destination,
            projectName: projectName,
        )
    }

    private func updateViewportSize(_ size: CGSize) {
        guard abs(viewportSize.width - size.width) > 0.5
            || abs(viewportSize.height - size.height) > 0.5 else { return }
        viewportSize = size
    }
}
