import CoreDomain
import DesignSystem
import SwiftUI

/// The Agents page's frame in the window (TC#134, docs/design/agents-page): the coordinator fills it
/// edge to edge and brings its own head. The inventory of workers and processes is the web dashboard's.
/// The Jev history, once a column here, is a sheet the page presents; `showsDecisions` opens it.
struct CockpitAgentsWorkspace<Coordinator: View>: View {
    let openSession: (SessionID) -> Void
    let openSettings: () -> Void
    @Binding var showsDecisions: Bool
    @ViewBuilder let coordinator: () -> Coordinator

    var body: some View {
        coordinator()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, WorkspaceGridLayout.toolbarClearance)
            .background(CockpitSignal.ink)
            .environment(\.agentsPageHost, AgentsPageHost(
                showsJev: $showsDecisions, openSettings: openSettings, openSession: openSession,
            ))
            // Presented here, so the history stays reachable while no coordinator is available.
            .cockpitSheet(isPresented: $showsDecisions) {
                CockpitAgentsWorkspaceDecisions(
                    openSession: openSession,
                    // A window shows one sheet: settings open once this one is gone.
                    openSettings: {
                        showsDecisions = false
                        openSettings()
                    },
                    close: { showsDecisions = false },
                )
            }
    }
}

extension CockpitRootView {
    func agentsWorkspace(statuses: [SessionID: SessionStatus]) -> some View {
        CockpitAgentsWorkspace(
            openSession: openAgentSession, openSettings: { showsSettings = true },
            showsDecisions: Binding(get: { showsJevActivity }, set: { shows in
                // Hiding Jev must keep this workspace open after a Jev-specific entrance.
                destination = .agents
                showsJevActivity = shows
            }), coordinator: {
                if let orchestration {
                    workflowDashboard(orchestration, statuses: statuses, embedded: true)
                } else {
                    // Signal's empty state on the page ground, no empty card around it (artboard
                    // `Agenten`); Jev's sheet is presented by the workspace, so it stays reachable.
                    CockpitSignalEmptyState(
                        String(localized: "Koordinator nicht verfügbar", bundle: .main),
                        systemImage: "point.3.connected.trianglepath.dotted",
                        message: String(
                            localized: "Die Orchestrierung wurde beim Start nicht eingerichtet.", bundle: .main,
                        ),
                        actionTitle: String(localized: "Entscheidungen (Jev)", bundle: .main),
                        action: { showsJevActivity = true },
                    )
                }
            },
        )
    }

    private func openAgentSession(_ id: SessionID) {
        guard let session = windowRegistry.hotSession(for: id) else { return }
        showsJevActivity = false
        showsOrchestrationDashboard = false
        focus(session)
    }
}
