import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SwiftUI

struct CockpitSidebar: View {
    let mode: SidebarPresentationMode
    @Binding var destination: SidebarDestination
    let projects: [PersistedProject]
    var chats: SidebarChats?
    var focusedChatID: SessionID?
    @AppStorage(ProjectFolderCategory.enabledKey) private var groupsByFolders = true
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @AppStorage(ProjectFolderCategory.rootKey) private var configuredProjectsRoot = ""
    /// Without `source` (previews, tests) the body projects these with the closures below.
    var sessions: [WorkspaceSession] = []
    var projectLeadSessionIDs: Set<SessionID> = []
    var finishedProjectIDs: Set<ProjectID>?
    var closedProjectIDs: Set<ProjectID> = []
    var isSessionRunning: (WorkspaceSession) -> Bool = { _ in false }
    var sessionStatus: ((WorkspaceSession) -> SessionStatus)?
    /// The region's feed and session rows (perf-1981): the body then reads the feed's snapshot only.
    var source: CockpitSidebarSource?
    /// The customer choices the region read; nil reads them per row.
    var customerProjectIDs: Set<ProjectID>?
    let isReachable: (PersistedProject) -> Bool
    @Binding var showsOrchestration: Bool
    @Binding var showsJev: Bool
    var orchestrationActivity: SidebarActivityIndicator.State = .none
    let orchestrationAvailable: Bool
    let actions: ProjectSidebarActions
    let openProject: (ProjectID) -> Void
    var recentWorkspace: CockpitRecentWorkspace?
    var recentSessions: [WorkspaceSession]?
    var openRecentProject: ((ProjectID) -> Void)?
    var openRecentSession: ((SessionID) -> Void)?
    @State private var query = ""
    let organizer = CockpitSidebarOrganizer.shared
    /// The project list keeps at least this height next to a tall usage footer.
    static let minimumListHeight: CGFloat = 160

    var body: some View {
        let presentation = projectPresentation
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            CockpitStallDiagnostics.sidebarBodies.counted(brand)
            CockpitSignalHairline()
            CockpitSidebarNavigation(
                mode: mode, destination: $destination, showsOrchestration: $showsOrchestration,
                showsJev: $showsJev, orchestrationAvailable: orchestrationAvailable,
                orchestrationActivity: orchestrationActivity,
            )
            CockpitSignalHairline()
            if mode == .expanded {
                SidebarFilterField(query: $query)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
                    recentSection(query: query)
                    chats.map { SidebarChatsSection(chats: $0, mode: mode, query: query, focusedChatID: focusedChatID) }
                    projectList(presentation.layout, projection: presentation.projection)
                }
                .frame(width: listWidth, alignment: .leading)
            }
            .recordsSidebarScrollForStallDiagnostics()
            .frame(minHeight: Self.minimumListHeight)
            Spacer(minLength: CockpitSpacing.medium)
            SidebarUsageFooter(isCompact: mode != .expanded)
        }
        .padding(CockpitSpacing.medium)
        .frame(width: sidebarWidth, alignment: .leading)
        .background(CockpitSignal.surface)
        .overlay(alignment: .trailing) { Rectangle().fill(CockpitSignal.stroke).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Projektseitenleiste")
    }

    private var brand: some View {
        HStack(spacing: CockpitSpacing.small) {
            Image(systemName: "terminal.fill")
                .font(.callout.weight(.bold))
                .foregroundStyle(CockpitSignal.paper)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(CockpitSignal.surfaceRaised),
                )
            if mode == .expanded {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Terminal Cockpit").font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
                    Text("Workspace Grid").font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
            }
        }
        .frame(height: 36)
        .padding(.horizontal, CockpitSpacing.small)
        .accessibilityElement(children: .combine)
    }

    private var projectPresentation: (layout: SidebarProjectLayout, projection: CockpitSidebarProjection) {
        let projection = source.map {
            CockpitSidebarProjection(snapshot: $0.feed.snapshot, statuses: .rows($0.rows))
        } ?? closureProjection
        let groupingRoot = groupsByFolders ? folderRoot : nil
        let layout = SidebarProjectLayout.make(
            projects: projects, query: query,
            activity: { projection.snapshot.activity(for: $0.id) },
            isFavorite: { organizer.isFavorite($0.id) },
            grouping: { SidebarGroupingMemo.grouping($0, root: groupingRoot, fallback: fallbackName) },
        )
        return (layout, projection)
    }

    /// A caller without a feed hands sessions and closures; projected here, in the body.
    private var closureProjection: CockpitSidebarProjection {
        let status = sessionStatus
        let inputs = CockpitSidebarSnapshot.Inputs(
            sessions: sessions, projectLeadSessionIDs: projectLeadSessionIDs, finishedProjectIDs: finishedProjectIDs,
            closedProjectIDs: closedProjectIDs,
        )
        return CockpitSidebarProjection(
            snapshot: .make(
                inputs, quietStatus: { CockpitSessionRowModel.quiet(status?($0) ?? .ready) },
                isRunning: isSessionRunning,
            ),
            statuses: .fixed(Dictionary(
                sessions.map { ($0.id, status?($0) ?? .ready) }, uniquingKeysWith: { first, _ in first },
            )),
        )
    }

    /// Resolves everything but the statuses into values; the row reads its own sessions' statuses, so
    /// a count moving in one session runs that row only, and an unchanged row skips its body.
    func projectRow(_ project: PersistedProject, projection: CockpitSidebarProjection) -> some View {
        let row = projection.snapshot.row(for: project.id)
        return CockpitSidebarProjectRow(
            project: project, mode: mode,
            isSelected: focusedChatID == nil && destination == .project(project.id)
                && !showsOrchestration && !showsJev,
            isReachable: isReachable(project), row: row, statuses: projection.rowStatuses.narrowed(to: row),
            isCustomerProject: customerProjectIDs.map { $0.contains(project.id) }
                ?? CockpitCustomerProjects.isCustomer(project),
            select: { openProject(project.id) }, actions: actions,
        )
        .equatable()
    }

    /// Everything the region compares before this body runs (`CockpitSidebarRegionContent`): all but
    /// the closures, which forward into the root's shared state, and the bindings.
    func showsSameValues(as other: Self) -> Bool {
        mode == other.mode && projects == other.projects && focusedChatID == other.focusedChatID
            && source == other.source && customerProjectIDs == other.customerProjectIDs
            && sessions == other.sessions && projectLeadSessionIDs == other.projectLeadSessionIDs
            && finishedProjectIDs == other.finishedProjectIDs && closedProjectIDs == other.closedProjectIDs
            && orchestrationActivity == other.orchestrationActivity
            && orchestrationAvailable == other.orchestrationAvailable
            && recentWorkspace === other.recentWorkspace && recentSessions == other.recentSessions
            && Self.sameChats(chats, other.chats)
    }

    private static func sameChats(_ lhs: SidebarChats?, _ rhs: SidebarChats?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.chats.elementsEqual(rhs.chats) {
            $0.session == $1.session && $0.isOpen == $1.isOpen && $0.status == $1.status && $0.provider == $1.provider
        }
    }

    /// Groups follow the folders below the projects root (configurable in the settings); a
    /// project's own group wins, and everything else falls under "Projekte".
    private var fallbackName: String {
        String(localized: "Projekte", bundle: .main)
    }

    private var folderRoot: String? {
        let configured = configuredProjectsRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? SidebarGroupingMemo.commonRoot(of: projects.map(\.canonicalPath)) : configured
    }

    private var sidebarWidth: CGFloat {
        mode == .compact ? CockpitLayout.compactSidebarWidth : CockpitLayout.expandedSidebarWidth
    }

    /// Rows keep the width beside a legacy scroller, shown or not, so their height never follows it
    /// (TC#325 H1: a wrapping chip let the scroller come and go at the clip edge, layout never settled).
    private var listWidth: CGFloat? {
        let legacyScroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return mode == .expanded ? sidebarWidth - 2 * CockpitSpacing.medium - legacyScroller : nil
    }
}

extension CockpitSidebar {
    /// Waiting, running, open and pinned projects stay in view, every other project once in a
    /// folder group that opens and closes on click. A filter shows a flat list of matches instead.
    /// The narrow sidebar shows only the running and pinned projects.
    @ViewBuilder
    func projectList(_ layout: SidebarProjectLayout, projection: CockpitSidebarProjection) -> some View {
        if layout.isFiltering {
            filterResults(layout.matches, projection: projection)
        } else {
            // Finished work first: it waits for the user's review (13.10.2026).
            pinnedSection(
                String(localized: "Fertig", bundle: .main), id: "finished", projects: layout.finished,
                projection: projection,
            )
            pinnedSection(
                String(localized: "Wartet", bundle: .main), id: "waiting", projects: layout.waiting,
                projection: projection,
            )
            pinnedSection(
                String(localized: "Laufend", bundle: .main), id: "running", projects: layout.running,
                projection: projection,
            )
            pinnedSection(
                String(localized: "Lead arbeitet", bundle: .main), id: "lead-working",
                projects: layout.leadWorking, projection: projection,
            )
            // Open sessions with nothing running; "Aktiv" read as work in progress next to "Laufend".
            pinnedSection(
                String(localized: "Offen", bundle: .main), id: "open", projects: layout.active,
                projection: projection,
            )
            pinnedSection(
                String(localized: "Manuell gestoppt", bundle: .main), id: "manually-stopped",
                projects: layout.manuallyStopped, projection: projection, showsWhenEmpty: true,
            )
            pinnedSection(
                String(localized: "Angehalten", bundle: .main), id: "stopped", projects: layout.stopped,
                projection: projection, showsWhenEmpty: true,
            )
            pinnedSection(
                String(localized: "Favoriten", bundle: .main), id: "favorites",
                projects: layout.favorites, projection: projection,
            )
            if mode == .expanded, !layout.groups.isEmpty {
                folderGroups(layout.groups, projection: projection)
            }
        }
    }
}

/// One project row from the snapshot. Its body reads the full statuses of its own sessions, their
/// background work and the stops, so the sidebar body reads none of them (perf-1981).
struct CockpitSidebarProjectRow: View, Equatable {
    let project: PersistedProject
    let mode: SidebarPresentationMode
    let isSelected: Bool
    let isReachable: Bool
    let row: CockpitSidebarSnapshot.Row
    let statuses: CockpitSidebarStatuses
    let isCustomerProject: Bool
    let select: () -> Void
    let actions: ProjectSidebarActions
    @Environment(\.sessionBackgroundWork) private var backgroundWork

    var body: some View {
        let workers = row.sessions.map { statuses.status(of: $0, isLead: false) }
        let leads = row.leads.map { statuses.status(of: $0, isLead: true) }
        let runtimeStatus = ProjectRuntimeStatus(
            sessionCount: row.sessions.count, statuses: workers, hasProjectLead: !row.leads.isEmpty,
            leadStatuses: leads, limitResetsAt: row.limitResetsAt,
        )
        let sessions = row.sessions + row.leads
        ProjectSidebarRow(
            project: project, mode: mode, isSelected: isSelected, isReachable: isReachable,
            runtimeStatus: runtimeStatus, runtimeSessions: sessions, runningSessionIDs: row.runningSessionIDs,
            sessionStatuses: Dictionary(
                zip(sessions.map(\.id), workers + leads), uniquingKeysWith: { first, _ in first },
            ),
            select: select, actions: actions,
            backgroundLabels: Array(row.sessions.flatMap { backgroundWork.runningLabels($0.id) }.prefix(5)),
            isProjectStopped: CockpitScopeStopLatch.shared.isStopped(project: project.id),
            stoppedTitle: runtimeStatus.status == .stopped ? stoppedTitle(sessions: sessions) : nil,
            isCustomerProject: isCustomerProject,
        )
        .equatable()
    }

    /// The stop a stopped project's row names, nil when its processes merely ended.
    private func stoppedTitle(sessions: [WorkspaceSession]) -> String? {
        let latch = CockpitScopeStopLatch.shared
        let stopped = sessions.filter {
            CockpitGlobalStopPolicy.shared.isStopped || latch.blocks(session: $0.id, project: project.id)
        }
        guard latch.isStopped(project: project.id) || !stopped.isEmpty else { return nil }
        let origins = stopped.map { latch.stopOrigin(session: $0.id, project: project.id) }
        let origin = latch.isStopped(project: project.id)
            ? latch.stopOrigin(session: nil, project: project.id)
            : origins.contains(.user) ? .user : Set(origins).count == 1 ? origins.first ?? nil : nil
        return ScopeStopLockBadge.title(origin: origin)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.project == rhs.project && lhs.mode == rhs.mode && lhs.isSelected == rhs.isSelected
                && lhs.isReachable == rhs.isReachable && lhs.row == rhs.row && lhs.statuses == rhs.statuses
                && lhs.isCustomerProject == rhs.isCustomerProject
        }
    }
}
