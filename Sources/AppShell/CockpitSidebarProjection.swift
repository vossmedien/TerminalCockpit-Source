import CoreDomain
import Foundation
import PersistenceAPI

/// A value rebuilt for each sidebar body, never retained across updates. The body builds it from the
/// feed's snapshot (`init(snapshot:statuses:)`); `activity` derives the snapshot's project activity,
/// and `prepareRows` resolves a project's runtime status directly for checks of the same rules.
@MainActor
struct CockpitSidebarProjection {
    struct Row {
        let sessions: [WorkspaceSession]
        let runtimeStatus: ProjectRuntimeStatus
        /// The project's leads: not counted as workers, but their model shows while they run.
        var leads: [WorkspaceSession] = []

        var sessionIDs: [SessionID] {
            sessions.map(\.id)
        }
    }

    private let sessionsByProject: [ProjectID: [WorkspaceSession]]
    private let projectLeadSessionIDs: Set<SessionID>
    private let manuallyStoppedSessionIDs: Set<SessionID>
    private let finishedProjectIDs: Set<ProjectID>?
    private let closedProjectIDs: Set<ProjectID>
    private var statuses: [SessionID: SessionStatus] = [:]
    private var rows: [ProjectID: Row] = [:]
    /// What the body hands its project rows (`CockpitSidebar.projectRow`).
    private(set) var snapshot = CockpitSidebarSnapshot()
    private(set) var rowStatuses = CockpitSidebarStatuses.fixed([:])

    init(snapshot: CockpitSidebarSnapshot, statuses: CockpitSidebarStatuses) {
        self.init(sessions: [])
        self.snapshot = snapshot
        rowStatuses = statuses
    }

    init(
        sessions: [WorkspaceSession], projectLeadSessionIDs: Set<SessionID> = [],
        finishedProjectIDs: Set<ProjectID>? = nil,
        closedProjectIDs: Set<ProjectID> = [],
        manuallyStoppedSessionIDs: Set<SessionID> = [],
    ) {
        sessionsByProject = Dictionary(grouping: sessions, by: \.projectID)
        self.projectLeadSessionIDs = projectLeadSessionIDs
        self.finishedProjectIDs = finishedProjectIDs
        self.closedProjectIDs = closedProjectIDs
        self.manuallyStoppedSessionIDs = manuallyStoppedSessionIDs
    }

    mutating func activity(
        for project: PersistedProject,
        isRunning: (WorkspaceSession) -> Bool,
        status: ((WorkspaceSession) -> SessionStatus)?,
    ) -> SidebarProjectActivity? {
        activity(forProject: project.id, isRunning: isRunning, status: status)
    }

    mutating func activity(
        forProject id: ProjectID,
        isRunning: (WorkspaceSession) -> Bool,
        status: ((WorkspaceSession) -> SessionStatus)?,
    ) -> SidebarProjectActivity? {
        let visible = sessionsByProject[id] ?? []
        guard !visible.isEmpty else {
            return finishedProjectIDs?.contains(id) == true && !closedProjectIDs.contains(id) ? .finished : nil
        }
        let statuses = visible.map { readStatus($0, using: status) }
        if SidebarProjectActivity.resolve(statuses) == .waiting {
            return .waiting
        }
        let workers = visible.filter { !projectLeadSessionIDs.contains($0.id) }
        if workers.contains(where: { readStatus($0, using: status).isBusy }) {
            return .running
        }
        if visible.contains(where: {
            projectLeadSessionIDs.contains($0.id) && readStatus($0, using: status).isBusy
        }) {
            return .leadWorking
        }
        if finishedProjectIDs?.contains(id) == true {
            if closedProjectIDs.contains(id) {
                return nil
            }
            return .finished
        }
        // Completion belongs to worker tasks. A permanent lead remains available after its
        // own goal ends and cannot finish a project or hide completed worker tasks.
        let liveWorkers = workers.filter(isRunning)
        let live = liveWorkers.isEmpty ? visible.filter(isRunning) : liveWorkers
        if live.isEmpty, statuses.allSatisfy({ status in
            if case .scopeStopped = status {
                return true
            }
            return status == .stopped
        }) {
            return stoppedActivity(visible, statuses)
        }
        // Workers that all report done list the project under "Fertig" before its completion is
        // accepted and quiet; only that accepted completion closes it (`closedProjectIDs`). Without this
        // the group stayed empty while every project with a lead showed "Offen" (26.10.2026).
        let completion = (liveWorkers.isEmpty ? workers : liveWorkers).map { readStatus($0, using: status) }
        return SidebarProjectActivity.isFinished(completion) ? .finished : .idle
    }

    /// Nothing runs and every tile reads as stopped. A lead whose process ended holds nothing:
    /// workers, questions and failures would read as busy or waiting, and a stop as `scopeStopped`.
    /// A project with only such leads rests under "Offen", not "Angehalten" (TC#65); its lead wakes
    /// with the next message or report.
    private func stoppedActivity(_ visible: [WorkspaceSession], _ statuses: [SessionStatus]) -> SidebarProjectActivity {
        if visible.contains(where: { manuallyStoppedSessionIDs.contains($0.id) }) {
            return .manuallyStopped
        }
        let dormantLeads = visible.allSatisfy { projectLeadSessionIDs.contains($0.id) }
            && statuses.allSatisfy { $0 == .stopped }
        return dormantLeads ? .idle : .stopped
    }

    /// Resolve row-only statuses before SwiftUI captures this immutable body projection.
    /// Collapsed groups and groups omitted by compact mode do not build project rows.
    mutating func prepareRows(
        layout: SidebarProjectLayout,
        mode: SidebarPresentationMode,
        isExpanded: (String) -> Bool,
        status: ((WorkspaceSession) -> SessionStatus)?,
    ) {
        let projects: [PersistedProject]
        if layout.isFiltering {
            projects = layout.matches
        } else {
            let pinned = layout.waiting + layout.running + layout.leadWorking + layout.active
                + layout.finished + layout.manuallyStopped + layout.stopped + layout.favorites
            let grouped = mode == .expanded
                ? layout.groups.filter { isExpanded($0.name) }.flatMap(\.sections).flatMap(\.projects)
                : []
            projects = pinned + grouped
        }
        for project in projects {
            let allSessions = sessionsByProject[project.id] ?? []
            let sessions = allSessions.filter { !projectLeadSessionIDs.contains($0.id) }
            let leads = allSessions.filter { projectLeadSessionIDs.contains($0.id) }
            rows[project.id] = Row(
                sessions: sessions,
                runtimeStatus: .init(
                    sessionCount: sessions.count,
                    statuses: sessions.map { readStatus($0, using: status) },
                    hasProjectLead: !leads.isEmpty,
                    leadStatuses: leads.map { readStatus($0, using: status) },
                    limitResetsAt: allSessions.compactMap { ClaudeActivityMonitor.shared.limitResets[$0.id] }.min(),
                ),
                leads: leads,
            )
        }
    }

    func row(for projectID: ProjectID) -> Row {
        rows[projectID] ?? Row(sessions: [], runtimeStatus: .init(sessionCount: 0))
    }

    func status(for sessionID: SessionID) -> SessionStatus {
        statuses[sessionID] ?? .ready
    }

    private mutating func readStatus(
        _ session: WorkspaceSession,
        using read: ((WorkspaceSession) -> SessionStatus)?,
    ) -> SessionStatus {
        if let status = statuses[session.id] {
            return status
        }
        let status = Self.shown(read?(session) ?? .ready, isLead: projectLeadSessionIDs.contains(session.id))
        statuses[session.id] = status
        return status
    }

    /// A lead whose own goal ended stays available: its `done` reads as ready.
    nonisolated static func shown(_ observed: SessionStatus, isLead: Bool) -> SessionStatus {
        isLead && observed == .done ? .ready : observed
    }
}

/// What the sidebar body reads (perf-1981): where each project stands and who belongs to its row,
/// projected from the quiet statuses, so a count moving inside a running turn leaves it equal. The
/// rows read their sessions' full statuses themselves (`CockpitSidebarStatuses`).
struct CockpitSidebarSnapshot: Equatable {
    struct Inputs: Equatable {
        var sessions: [WorkspaceSession]
        var projectLeadSessionIDs: Set<SessionID> = []
        var finishedProjectIDs: Set<ProjectID>?
        var closedProjectIDs: Set<ProjectID> = []
    }

    struct Row: Equatable {
        var sessions: [WorkspaceSession] = []
        /// The project's leads: not counted as workers, but their model shows while they run.
        var leads: [WorkspaceSession] = []
        var runningSessionIDs: Set<SessionID> = []
        var limitResetsAt: Date?
    }

    private(set) var activities: [ProjectID: SidebarProjectActivity] = [:]
    private(set) var rows: [ProjectID: Row] = [:]

    func activity(for projectID: ProjectID) -> SidebarProjectActivity? {
        activities[projectID]
    }

    func row(for projectID: ProjectID) -> Row {
        rows[projectID] ?? Row()
    }

    /// Every project with sessions and every finished one; the stops and limits come from their stores.
    @MainActor
    static func make(
        _ inputs: Inputs, quietStatus: @escaping (WorkspaceSession) -> SessionStatus,
        isRunning: (WorkspaceSession) -> Bool,
    ) -> Self {
        let latch = CockpitScopeStopLatch.shared
        let leadIDs = inputs.projectLeadSessionIDs
        var projection = CockpitSidebarProjection(
            sessions: inputs.sessions, projectLeadSessionIDs: leadIDs, finishedProjectIDs: inputs.finishedProjectIDs,
            closedProjectIDs: inputs.closedProjectIDs,
            manuallyStoppedSessionIDs: Set(inputs.sessions.filter {
                latch.stopOrigin(session: $0.id, project: $0.projectID) == .user
            }.map(\.id)),
        )
        let byProject = Dictionary(grouping: inputs.sessions, by: \.projectID)
        var snapshot = Self()
        for id in Set(byProject.keys).union(inputs.finishedProjectIDs ?? []) {
            snapshot.activities[id] = projection.activity(forProject: id, isRunning: isRunning, status: quietStatus)
        }
        let limits = ClaudeActivityMonitor.shared.limitResets
        for (id, all) in byProject {
            snapshot.rows[id] = Row(
                sessions: all.filter { !leadIDs.contains($0.id) }, leads: all.filter { leadIDs.contains($0.id) },
                runningSessionIDs: Set(all.filter(isRunning).map(\.id)),
                limitResetsAt: all.compactMap { limits[$0.id] }.min(),
            )
        }
        return snapshot
    }
}

/// Where a project row reads its sessions' full statuses: the session rows in the app, so a count
/// wakes only that row (TC#79); fixed values for callers that hand the statuses as a closure.
enum CockpitSidebarStatuses: Equatable {
    case rows(CockpitSessionRowLookup)
    case fixed([SessionID: SessionStatus])

    @MainActor
    func status(of session: WorkspaceSession, isLead: Bool) -> SessionStatus {
        let observed = switch self {
        case let .rows(rows): rows.status(session.id) ?? .checking
        case let .fixed(statuses): statuses[session.id] ?? .ready
        }
        return CockpitSidebarProjection.shown(observed, isLead: isLead)
    }

    /// Fixed values only of `row`'s sessions, so another project's change leaves the row equal.
    func narrowed(to row: CockpitSidebarSnapshot.Row) -> Self {
        guard case let .fixed(all) = self else { return self }
        let own = (row.sessions + row.leads).compactMap { session in all[session.id].map { (session.id, $0) } }
        return .fixed(Dictionary(own, uniquingKeysWith: { first, _ in first }))
    }
}

extension ProjectRuntimeStatus {
    /// Only leads, and their processes ended without a stop: the project rests, nothing is held.
    var restsOnDormantLead: Bool {
        statuses.isEmpty && !leadStatuses.isEmpty && leadStatuses.allSatisfy { $0 == .stopped }
    }

    /// What the row says when its processes ended and no stop names itself.
    var endedTitle: String {
        restsOnDormantLead
            ? String(localized: "Lead ruht", bundle: .main)
            : String(localized: "Prozess beendet", bundle: .main)
    }
}
