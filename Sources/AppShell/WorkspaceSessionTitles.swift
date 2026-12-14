import CoreDomain
import Foundation
import OrchestrationFeature

/// Presentation only: a historical lead name never grants a role or changes a session binding.
enum WorkspaceSessionTitles {
    @MainActor
    static func tileTitle(_ session: WorkspaceSession, orchestration: OrchestrationController?) -> String {
        tileTitle(
            session, projectLead: orchestration?.projectLead(for: session.projectID),
            taskGoal: taskGoal(orchestration?.liveSnapshots[session.id], for: session),
            checklist: SessionChecklistMonitor.shared.lists[session.id],
        )
    }

    static func taskGoal(_ snapshot: OrchestrationRuntimeSnapshot?, for session: WorkspaceSession) -> String? {
        guard let snapshot, snapshot.identity.projectID == session.projectID,
              snapshot.identity.sessionID == session.id, snapshot.identity.accountID == session.accountID,
              snapshot.identity.threadID == session.threadID else { return nil }
        return snapshot.goal
    }

    static func tileTitle(
        _ session: WorkspaceSession, projectLead: ProjectLeadBinding?,
        taskGoal: String? = nil, checklist: SessionChecklist? = nil,
    ) -> String {
        guard let projectLead, projectLead.projectID == session.projectID,
              projectLead.sessionID != session.id,
              session.session == "Projekt-Lead · \(session.project)" else { return session.session }

        let item = checklist?.activeItem ?? checklist?.items.first { $0.state == .pending }
        let task = [taskGoal, item?.activeTitle, item?.title]
            .compactMap { $0?.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .first { !$0.isEmpty && !$0.hasPrefix("Projekt-Lead") }
        if let task {
            return String(localized: "Teilaufgabe · \(task)", bundle: .main)
        }
        return String(localized: "Teilaufgabe · ehemaliger Projekt-Lead", bundle: .main)
    }
}
