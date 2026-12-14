import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

extension OrchestrationDashboard {
    /// The Agents page (TC#134): the dashboard only hands its data to `AgentsPage`, which lays out the
    /// conversation and the situation rail.
    func embeddedContent(_ state: OrchestrationDashboardState) -> some View {
        let settings = controller.state.settings
        return AgentsPage(
            controller: controller, sessions: sessions,
            waiting: filteredRequests.map(AgentsWaitingItem.request)
                + state.proposals.map { .proposal($0, project: projectName(for: $0.taskID)) },
            requests: requests,
            scope: .init(
                supervised: Set(settings.selectedSessions.map(\.sessionID))
                    .union((settings.projectLeads ?? []).map(\.sessionID)),
                held: Set(controller.quotaPausedSessionIDs).union(controller.usageLimitedSessionIDs),
                status: liveStatus, isRunning: isRunning,
            ),
            actions: .init(
                resume: resume, openDetails: openDetails, switchSessions: switchSessions, openSession: openSession,
                openNamed: { name in
                    if let session = OrchestrationSessionLookup.session(named: name, in: sessions) {
                        openSession(session.id)
                    }
                },
                projectName: projectName(for:),
                entryProject: { id in
                    controller.state.journal.first { $0.actionID == id }.map { projectName(for: $0.taskID) }
                },
                contextReports: contextReports,
            ),
            voice: .init(
                dictation: dictation,
                targets: sessions.filter { isRunning($0.id) }.map {
                    .init(id: $0.id.rawValue, name: "\($0.project) · \($0.session)")
                },
                execute: executeVoice,
            ),
        )
    }
}
