import SwiftUI

extension CockpitRootView {
    var workspaceModeBinding: Binding<WorkspaceMode> {
        Binding(get: {
            if showsJevActivity {
                return .jev
            }
            if showsOrchestrationDashboard {
                return .orchestration
            }
            return .grid
        }, set: { mode in
            showsSessionHistory = false
            switch mode {
            case .grid: showGrid()
            case .jev: jevActivityBinding.wrappedValue = true
            case .orchestration:
                if orchestration != nil {
                    orchestrationDashboardBinding.wrappedValue = true
                }
            }
        })
    }

    var jevActivityBinding: Binding<Bool> {
        Binding(get: { showsJevActivity }, set: { show in
            showsJevActivity = show
            if show {
                showsSessionHistory = false
                showsOrchestrationDashboard = false
                if focusedSessionID != nil {
                    dismissFocusedSession()
                }
            }
        })
    }

    /// The grid from anywhere: leaves the large view, the orchestration and Jev.
    private func showGrid() {
        showsOrchestrationDashboard = false
        showsJevActivity = false
        if focusedSessionID != nil {
            dismissFocusedSession()
        }
    }

    var jevActivityView: some View {
        JevActivityView(
            sessions: workspaceTiles.visibleSessions(in: workspaceSessions),
            subagents: sessionSubagentIndex,
            openSession: { id in
                guard let session = workspaceSessions.first(where: { $0.id == id }) else { return }
                showsJevActivity = false
                focus(session)
            },
            openSettings: { showsSettings = true },
        )
    }
}
