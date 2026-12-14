import CockpitProjection
import CoreDomain
import Observation
import SwiftUI

/// Read observable projections inside these bodies, not while constructing the root. Each region
/// keeps its own SwiftUI dependencies; a question or sidebar update need not rebuild the tile tree.
/// Per-session values reach the subtree as one stable lookup (`CockpitSessionRowLookup`): a tile or
/// row reads its own `CockpitSessionRowModel`, so a change of one session re-renders neither the
/// region nor the readers of other sessions (TC#79). While the hub serves the window, the rows are the
/// tiles area's (ADR 0062): subscribed while this region is on screen.
struct CockpitRootWorkspaceRegion: View {
    let root: CockpitRootView

    var body: some View {
        let rows = root.sessionRowLookup()
        CockpitStallDiagnostics.workspaceBodies.counted(root.workspace(rows: rows))
            .modifier(CockpitSessionRowsEnvironment(rows: rows))
            .modifier(CockpitRootActivityRegion(root: root))
            .onDisappear {
                if CockpitProjectionAreas.serves(root) {
                    CockpitProjectionTiles.shared.release()
                }
            }
    }
}

/// While the hub serves the window, the sidebar's facts come from its area (ADR 0062), subscribed while
/// the sidebar is on screen; otherwise from the root's memo. The projects' activity and rows come from
/// `sidebarFeed`, projected outside the sidebar body (perf-1981).
struct CockpitRootSidebarRegion: View {
    let root: CockpitRootView
    let mode: SidebarPresentationMode
    @State private var feed = CockpitAreaFeed<CockpitSidebarRow>()
    @State private var sidebarFeed = CockpitSidebarFeed()

    var body: some View {
        let rows = root.sessionRowLookup()
        let facts = CockpitProjectionAreas.serves(root) ? root.sidebarAreaFacts(feed) : root.memoizedRootFacts()
        root.sidebarRegion(mode: mode, facts: facts, rows: rows, feed: sidebarFeed)
            .modifier(CockpitSessionRowsEnvironment(rows: rows))
            .modifier(CockpitRootActivityRegion(root: root))
            .onAppear { sidebarFeed.resume() }
            .onDisappear {
                feed.stop()
                sidebarFeed.stop()
            }
    }
}

/// The sidebar's projection outside its body (perf-1981). The body projected every session and read
/// each full status, so a count of any session re-rendered the whole sidebar, 2.6–5.8 times a second
/// even in the background. The feed reads the quiet statuses, processes and stops under observation
/// tracking and publishes `snapshot` only when it differs; held by the region like an area feed
/// (ADR 0062). The first projection runs at once, later ones on the turn after a change.
@MainActor
@Observable
final class CockpitSidebarFeed {
    private(set) var snapshot = CockpitSidebarSnapshot()
    /// Projections run; tests read it to prove that an unseen change projected nothing.
    @ObservationIgnored private(set) var projections = 0
    @ObservationIgnored private var inputs: CockpitSidebarSnapshot.Inputs?
    @ObservationIgnored private var rows = CockpitSessionRowLookup.empty
    @ObservationIgnored private var isRunning: @MainActor (SessionID) -> Bool = { _ in false }
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var scheduled = false
    @ObservationIgnored private var isStopped = false

    /// Called with every region body; projects again only when the inputs differ. Off screen it only
    /// keeps them: `resume` projects them at once when the sidebar shows again.
    func follow(
        _ inputs: CockpitSidebarSnapshot.Inputs, rows: CockpitSessionRowLookup,
        isRunning: @escaping @MainActor (SessionID) -> Bool,
    ) {
        self.isRunning = isRunning
        guard inputs != self.inputs || rows != self.rows else { return }
        let first = self.inputs == nil
        self.inputs = inputs
        self.rows = rows
        guard !isStopped else { return }
        if first {
            project()
        } else {
            schedule()
        }
    }

    /// Off screen: neither a tracked change nor new inputs project until `resume`.
    func stop() {
        isStopped = true
        generation &+= 1
    }

    func resume() {
        guard isStopped, inputs != nil else { return }
        isStopped = false
        project()
    }

    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            if !isStopped {
                project()
            }
        }
    }

    private func project() {
        guard let inputs else { return }
        generation &+= 1
        let generation = generation
        let rows = rows
        let isRunning = isRunning
        let next = withObservationTracking {
            CockpitSidebarSnapshot.make(
                inputs, quietStatus: { rows.quietStatus($0.id) ?? .checking }, isRunning: { isRunning($0.id) },
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.inputChanged(generation) }
        }
        projections += 1
        if next != snapshot {
            snapshot = next
        }
    }

    /// Runs in a later turn, never in the observed value's willSet.
    private func inputChanged(_ generation: Int) {
        guard generation == self.generation, !isStopped else { return }
        schedule()
    }
}

/// The region's feed and the session rows its project rows read; equal while it names the same ones.
struct CockpitSidebarSource: Equatable {
    let feed: CockpitSidebarFeed
    let rows: CockpitSessionRowLookup

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.feed === rhs.feed && lhs.rows == rhs.rows
    }
}

/// The sidebar compared by what it shows before its body runs: the region builds it with fresh
/// closures and bindings on every update, which SwiftUI cannot compare (perf-1981). The closures
/// forward into the root's shared state, so an older one stays valid; the bindings' values are kept
/// here, because an older binding reads the current value.
private struct CockpitSidebarRegionContent: View, Equatable {
    let sidebar: CockpitSidebar
    let destination: SidebarDestination
    let showsOrchestration: Bool
    let showsJev: Bool

    var body: some View {
        sidebar
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.destination == rhs.destination && lhs.showsOrchestration == rhs.showsOrchestration
                && lhs.showsJev == rhs.showsJev && lhs.sidebar.showsSameValues(as: rhs.sidebar)
        }
    }
}

/// The three per-session environment values, all backed by the same rows.
struct CockpitSessionRowsEnvironment: ViewModifier {
    let rows: CockpitSessionRowLookup

    func body(content: Content) -> some View {
        content
            .environment(\.sessionSubagents, SessionSubagentLookup(rows: rows))
            .environment(\.sessionBackgroundWork, SessionBackgroundWorkLookup(rows: rows))
            .environment(\.sessionStatusProvider, SessionStatusProvider(rows: rows))
    }
}

/// The activity listing in a modifier body of its own: a new entry updates the readers of
/// `workerActivity`, not the region it decorates.
private struct CockpitRootActivityRegion: ViewModifier {
    let root: CockpitRootView

    func body(content: Content) -> some View {
        let facts = root.memoizedActivityFacts()
        content.environment(\.workerActivity, root.workerActivityContext(
            entries: facts.activityEntries, projectNames: facts.projectNames,
        ))
    }
}

struct CockpitRootSubagentRegion: View {
    let root: CockpitRootView
    let target: SubagentViewerTarget

    var body: some View {
        SubagentTranscriptView(target: target)
            .environment(\.orchestrationController, root.orchestration)
            .environment(\.subagentViewer, root.subagentViewer)
            .modifier(CockpitRootActivityRegion(root: root))
    }
}

struct CockpitRootCommandRegion: ViewModifier {
    let root: CockpitRootView

    func body(content: Content) -> some View {
        let visible = root.filteredSessions(rows: root.sessionRowLookup())
        content.focusedSceneValue(\.cockpitCommandActions, root.commandActions(visible: visible))
    }
}

struct CockpitRootToolbarRegion: CustomizableToolbarContent {
    let root: CockpitRootView
    let mode: SidebarPresentationMode

    var body: some CustomizableToolbarContent {
        // Keep the filter lazy: a valid focused session needs no facts projection for selection.
        let session = CockpitRootView.commandSession(
            root.workspaceSessions,
            visible: root.filteredSessions(rows: root.sessionRowLookup()),
            focused: root.focusedSessionID, selected: root.selectedSessionID,
        )
        root.toolbarContent(effectiveMode: mode, commandSession: session)
    }
}

private extension CockpitRootView {
    func sidebarRegion(
        mode: SidebarPresentationMode,
        facts: CockpitRootFacts,
        rows: CockpitSessionRowLookup,
        feed: CockpitSidebarFeed,
    ) -> some View {
        let closed = CockpitSidebarOrganizer.shared.closedProjects(matching: projectCompletionIdentities(
            completed: facts.completed, finished: facts.finished,
        ))
        let focused = workspaceSessions.first { $0.id.rawValue == focusedSessionID }
        let leads = Set((orchestration?.state.settings.projectLeads ?? []).map(\.sessionID)
            + (orchestration?.state.settings.projectLeadAssignments ?? []).compactMap { $0.provisioning?.sessionID })
        let projects = projectController.listedProjects
        feed.follow(
            .init(
                sessions: workspaceTiles.visibleSessions(in: workspaceSessions), projectLeadSessionIDs: leads,
                finishedProjectIDs: facts.finished, closedProjectIDs: closed,
            ),
            rows: rows, isRunning: { runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true },
        )
        let sidebar = CockpitSidebar(
            mode: mode, destination: sidebarDestinationBinding, projects: projects,
            chats: sidebarChats(statuses: rows.statuses(workspaceSessions.filter(isChat).map(\.id))),
            focusedChatID: focused.flatMap { isChat($0) ? $0.id : nil },
            source: .init(feed: feed, rows: rows),
            customerProjectIDs: Set(projects.filter { CockpitCustomerProjects.isCustomer($0) }.map(\.id)),
            isReachable: projectController.isReachable, showsOrchestration: orchestrationDashboardBinding,
            showsJev: jevActivityBinding, orchestrationActivity: orchestrationActivity,
            orchestrationAvailable: orchestration != nil, actions: projectActions,
            openProject: { navigate(to: .project($0)) }, recentWorkspace: recentWorkspace,
            recentSessions: workspaceSessions, openRecentProject: { navigate(to: .project($0)) },
            openRecentSession: openRecentSession,
        )
        return CockpitSidebarRegionContent(
            sidebar: sidebar, destination: destination, showsOrchestration: showsOrchestrationDashboard,
            showsJev: showsJevActivity,
        )
        .equatable()
    }
}
