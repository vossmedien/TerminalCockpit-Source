import CoreDomain
import OrchestrationFeature
import SwiftUI

extension CockpitRootView {
    func workflowGrid(
        shown: [WorkspaceSession], scope: [WorkspaceSession], statuses: [SessionID: SessionStatus],
    ) -> some View {
        let leadID = projectLeadSessionIDInGrid
        let terminalSessions = shown.filter { $0.id != leadID }
        return WorkspaceOverview(
            destination: destination,
            projectName: selectedProjectName,
            sessions: terminalSessions,
            statusSessions: scope.filter { $0.id != leadID },
            statuses: statuses,
            activityFilter: sessionActivityFilterBinding,
            backgroundSessions: backgroundSessions,
            emptyState: workspaceEmptyState,
            runtimeStore: runtimeStore,
            sessionCatalog: sessionCatalogController,
            usageController: usageController,
            sessionActions: sessionActions,
            projects: projectController.listedProjects,
            tileLayouts: visibleTileLayouts,
            selectedSessionID: selectedSessionID,
            select: selectWorkspaceSession,
            focus: focusGridSession,
            switchSession: { commandSessionPicker = $0 },
            interrupt: interruptSession,
            reopen: reopenTile,
            stop: stopSession,
            reorder: reorderSessionTiles,
            cleanup: cleanupClosedTile,
            cleanupStopped: cleanupClosedTiles,
            resize: resizeSessionTiles,
            performEmptyStateAction: performEmptyStateAction,
            arrange: arrangeSessionTiles,
            newSession: gridNewSessionActions,
            projectLeadHeader: selectedProjectID.map {
                AnyView(CockpitRootProjectLeadHeaderRegion(root: self, projectID: $0))
            },
            prefersSingleRowForThree: threeProjectSessions,
            goalRevision: sessionGoalUIRevision,
            refreshEpoch: Int(Date().timeIntervalSince1970 / 30),
        )
        .equatable()
    }

    func workflowDashboard(
        _ orchestration: OrchestrationController, statuses: [SessionID: SessionStatus], embedded: Bool = false,
    ) -> some View {
        OrchestrationDashboard(
            controller: orchestration,
            sessions: workspaceSessions,
            embedded: embedded,
            openDetails: { showsOrchestration = true },
            resume: resumeOrchestration,
            openSession: { id in
                guard let session = workspaceSessions.first(where: { $0.id == id }) else { return }
                showsOrchestrationDashboard = false
                focus(session)
            },
            switchAccount: { id in
                guard let session = workspaceSessions.first(where: { $0.id == id }) else { return }
                requestAccountHandoff(for: session)
            },
            switchSessions: { requestBulkRuntimeSwitch() },
            liveStatus: { statuses[$0] },
            contextReports: contextReports,
            requests: orchestrationRequests,
            dictation: OrchestratorDictation(controller: voiceInputController, start: startOrchestratorDictation),
            executeVoice: { await executeVoice($0) },
            isRunning: { runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true },
        )
    }

    var threeProjectSessions: Bool {
        guard case let .project(id) = destination else { return false }
        let leadID = orchestration?.projectLead(for: id)?.sessionID
        return workspaceTiles.visibleSessions(in: workspaceSessions).count {
            $0.projectID == id && $0.id != leadID
        } == 3
    }

    private var projectLeadSessionIDInGrid: SessionID? {
        guard case let .project(id) = destination else { return nil }
        return orchestration?.projectLead(for: id)?.sessionID
    }

    func focusGridSession(_ session: WorkspaceSession) {
        if destination == .recent {
            openRecentSession(session.id)
        } else {
            focus(session)
        }
    }

    func clearHiddenGridSelection(_ shown: [SessionID]) {
        guard let selectedSessionID, !shown.contains(SessionID(rawValue: selectedSessionID)) else { return }
        self.selectedSessionID = nil
    }

    var gridNewSessionActions: NewSessionActions? {
        selectedProjectForNewSession.map { project in
            project.kind == .chats ? NewSessionActions(quick: newChat, custom: newChat, lastSettings: nil)
                : NewSessionActions(
                    quick: { startNewSessionWithLastSettings(in: project) },
                    custom: { requestNewSession(in: project) },
                    lastSettings: lastSessionSettingsSummary(for: project),
                )
        }
    }
}

private struct CockpitRootProjectLeadHeaderRegion: View {
    let root: CockpitRootView
    let projectID: ProjectID

    var body: some View {
        root.projectLeadHeader(projectID)
    }
}
