import CoreDomain
import Foundation

/// Project leads and the orchestrator never carry a native goal: not their role, not their first and
/// not any later concrete request (user rule 18.10.2026). Their instructions say what they do; an
/// ended or cleared lead goal set again by the Cockpit looped lead and stop hook endlessly (capcom
/// 83C388, sixt D7BFD1, 17.10.2026). Workers keep their goals.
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
