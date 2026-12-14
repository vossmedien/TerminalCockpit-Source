import CoreDomain
import Foundation

@MainActor
enum CockpitGoalFreeRoles {
    /// Refreshed from the orchestration settings by the root view; `CockpitClaudeGoals.set` reads it.
    static var current = Set<SessionID>()

    static func ids(settings: OrchestrationSettings?, sessions: [WorkspaceSession]) -> Set<SessionID> {
        guard let settings else { return [] }
        var ids = Set((settings.projectLeads ?? []).map(\.sessionID))
        ids.formUnion((settings.projectLeadAssignments ?? []).map(\.provisioningSessionID))
        if let coordinator = settings.orchestratorThreadID, !coordinator.isEmpty {
            ids.formUnion(sessions.filter { $0.threadID == coordinator }.map(\.id))
        }
        return ids
    }

    static func refuses(_ id: SessionID) -> Bool {
        current.contains(id)
    }

    nonisolated static var refusal: String {
        String(
            localized: "Projektleads und der Orchestrator führen kein natives Ziel; Ziel nicht gesetzt.",
            bundle: .main,
        )
    }
}

struct GoalFreeRoleRefusal: LocalizedError {
    var errorDescription: String? {
        CockpitGoalFreeRoles.refusal
    }
}

extension CockpitRootView {
    /// The live answer, refreshing the shared set for paths without the root view.
    func isGoalFreeRole(_ id: SessionID) -> Bool {
        refreshGoalFreeRoles()
        return CockpitGoalFreeRoles.refuses(id)
    }

    func refreshGoalFreeRoles() {
        CockpitGoalFreeRoles.current = CockpitGoalFreeRoles.ids(
            settings: orchestration?.state.settings, sessions: workspaceSessions,
        )
    }
}
