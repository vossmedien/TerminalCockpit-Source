import AutomationDomain
import CockpitInboxFeature
import Foundation
import ProjectFeature

extension CockpitScheduleControlAdapter {
    func targetContext(_ request: ScheduleControlRequest, body: [String: Any]) async throws -> [String: Any] {
        guard let targetID = body["target_session_id"] as? String ?? request.caller.sessionID else {
            // A coordinator has no implicit session target.
            return ["state": "not_requested"]
        }
        guard let id = UUID(uuidString: targetID) else {
            throw ScheduleControlError.invalid
        }
        guard let contextReader else { throw ScheduleControlError.unavailable }
        do {
            let (context, state) = try await contextReader(request, id)
            let target = context.target
            return [
                "state": "observed", "goal_state": state,
                "target": [
                    "kind": "session", "project_id": target.projectID.rawValue.uuidString,
                    "session_id": target.sessionID.rawValue.uuidString,
                    "account_id": target.accountID.rawValue.uuidString,
                    "provider": target.provider, "thread_id": target.threadID as Any? ?? NSNull(),
                    "original_cwd": context.workingDirectory,
                    "goal_created_at": context.goalCreatedAt as Any? ?? NSNull(),
                    "goal_objective_sha256": context.goalObjectiveSHA256 as Any? ?? NSNull(),
                    "goal_token_budget": context.goalTokenBudget as Any? ?? NSNull(),
                ],
            ]
        } catch ScheduleControlError.unavailable {
            return ["state": "unavailable"]
        }
    }
}
