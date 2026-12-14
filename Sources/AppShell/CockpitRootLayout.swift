import CodexAPI
import CoreDomain
import PersistenceAPI
import SwiftUI

extension CockpitRootView {
    var sidebarDestinationBinding: Binding<SidebarDestination> {
        Binding(
            get: { destination },
            set: { navigate(to: $0) },
        )
    }

    func navigate(to target: SidebarDestination) {
        if target != destination, case let .project(projectID) = target {
            let leadID = orchestration?.projectLead(for: projectID)?.sessionID
            let sessions = workspaceTiles.visibleSessions(in: workspaceSessions).filter {
                $0.projectID == projectID && $0.id != leadID
            }
            // The statuses the sidebar shows, from the session rows: a fresh projection over every
            // session ran on each project switch.
            let rows = sessionRowLookup()
            sessionActivityFilter = sessionActivityFilter.revealingProjectOnNavigation(sessions) {
                rows.quietStatus($0.id) ?? .checking
            }
        }
        if target == .agents || target == .history {
            showsSessionHistory = false
        }
        showsOrchestrationDashboard = false
        showsJevActivity = false
        destination = target
        if case let .project(id) = target, projectController.projects.contains(where: { $0.id == id }) {
            recentWorkspace.recordManualOpen(.project(id))
        }
        selectedSessionID = nil
        if focusedSessionID != nil {
            dismissFocusedSession()
        } else {
            persistWindowLayout()
        }
    }

    var sidebarMode: SidebarPresentationMode {
        get { SidebarPresentationMode(rawValue: sidebarModeRaw) ?? .expanded }
        nonmutating set { sidebarModeRaw = newValue.rawValue }
    }

    var sidebarBinding: Binding<SidebarPresentationMode> {
        Binding(get: { sidebarMode }, set: { sidebarMode = $0 })
    }

    /// Reads the rows only where a branch needs statuses over many sessions, and then their quiet
    /// status: a count moving inside one kind of work changes no filter or counter (TC#79). ⌘Y opens the
    /// history from every branch, the focused session and a hidden sidebar included.
    func workspace(rows: CockpitSessionRowLookup) -> some View {
        workspaceContent(rows: rows).background { historyShortcut }
    }

    @ViewBuilder
    private func workspaceContent(rows: CockpitSessionRowLookup) -> some View {
        if let focusedSession = workspaceSessions.first(where: { $0.id.rawValue == focusedSessionID }),
           let ownerID = focusedOwnerID {
            FocusedSessionView(
                session: focusedSession,
                runtime: runtimeStore.runtime(for: focusedSession.id),
                reference: sessionCatalogController.reference(for: focusedSession),
                usageState: usageController.state(for: focusedSession.accountID),
                ownerID: ownerID,
                dismiss: dismissFocusedSession,
                sessionActions: sessionActions(for: focusedSession),
            )
        } else if showsJevActivity || showsOrchestrationDashboard || destination == .agents {
            agentsWorkspace(statuses: rows.statuses(workspaceSessions.map(\.id)))
        } else if destination == .history {
            historyWorkspace
        } else {
            let scope = destinationSessions
            let shown = sessionActivityFilter.apply(to: scope) { rows.quietStatus($0.id) ?? .checking }
            CockpitSessionsWorkspace(
                showsHistory: showsSessionHistory, closeHistory: { showsSessionHistory = false },
                openFullHistory: openHistory,
                content: {
                    workflowGrid(shown: shown, scope: scope, statuses: rows.statuses(scope.map(\.id), quiet: true))
                        .onChange(of: shown.map(\.id)) { _, ids in clearHiddenGridSelection(ids) }
                },
                history: { sessionHistoryView },
            )
        }
    }

    var destinationSessions: [WorkspaceSession] {
        if destination == .recent {
            return recentSessions(matching: searchText)
        }
        return WorkspaceSessionFilter.apply(
            to: workspaceTiles.visibleSessions(in: workspaceSessions),
            destination: destination,
            query: searchText,
        )
    }

    var filteredSessions: [WorkspaceSession] {
        guard sessionActivityFilter != .all else { return destinationSessions }
        return filteredSessions(rows: sessionRowLookup())
    }

    /// The filter decides by kind of status; only a non-empty filter reads the rows.
    func filteredSessions(rows: CockpitSessionRowLookup) -> [WorkspaceSession] {
        sessionActivityFilter.apply(to: destinationSessions) { rows.quietStatus($0.id) ?? .checking }
    }

    var sessionActivityFilter: SessionActivitySelection {
        get { SessionActivitySelection(rawValue: sessionActivityFilterRaw) }
        nonmutating set { sessionActivityFilterRaw = newValue.rawValue }
    }

    var sessionActivityFilterBinding: Binding<SessionActivitySelection> {
        Binding(get: { sessionActivityFilter }, set: { sessionActivityFilter = $0 })
    }

    /// Closed tiles to reopen or clean up; closed chats wait under "Ältere Chats" instead.
    var backgroundSessions: [WorkspaceSession] {
        guard destination != .recent else { return [] }
        return
            WorkspaceSessionFilter.apply(
                to: CockpitClosedTiles
                    .sorted(workspaceTiles.closedSessions(in: allWorkspaceSessions).filter { !isChat($0) }),
                destination: destination,
                query: searchText,
            )
    }

    var workspaceEmptyState: WorkspaceEmptyState {
        let projectName: String? = if case let .project(projectID) = destination {
            projectController.projects.first(where: { $0.id == projectID })?.name
        } else {
            nil
        }
        let hiddenByFilter = destinationSessions.count
        if sessionActivityFilter != .all, hiddenByFilter > 0 {
            return .hiddenByActivityFilter(sessionActivityFilter, count: hiddenByFilter)
        }
        return WorkspaceEmptyState.resolve(
            sessions: workspaceTiles.visibleSessions(in: workspaceSessions),
            destination: destination,
            query: searchText,
            projectName: projectName,
            hasProjects: !projectController.listedProjects.isEmpty,
            hasClosedSessions: !backgroundSessions.isEmpty,
            hasConfiguredAccount: !accountController.accounts.isEmpty,
            hasSignedInAccount: hasSignedInAccount,
            canTargetProject: contextualNewSessionProject != nil,
        )
    }

    var contextualNewSessionProject: PersistedProject? {
        if let selectedProjectID {
            return projectController.projects.first { $0.id == selectedProjectID }
        }
        return projectController.listedProjects.count == 1 ? projectController.listedProjects.first : nil
    }

    var hasSignedInAccount: Bool {
        accountController.accounts.contains { account in
            account.status.permitsSessionCreation
        }
    }

    var selectedProjectID: ProjectID? {
        guard case let .project(projectID) = destination else { return nil }
        return projectID
    }

    var selectedProjectName: String? {
        guard let selectedProjectID else { return nil }
        return projectController.projects.first(where: { $0.id == selectedProjectID })?.name
    }

    /// The project shown in the grid, so its header can offer "Neue Session".
    var selectedProjectForNewSession: PersistedProject? {
        guard case let .project(projectID) = destination else { return nil }
        return projectController.projects.first { $0.id == projectID }
    }
}
