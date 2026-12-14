import Foundation

extension DelegationMCPServer {
    func controlResult(_ name: String?, arguments: [String: Any]) throws -> [String: Any] {
        switch name {
        case "cockpit_session_project_move", "cockpit_session_project_move_status":
            try sessionProjectMove(arguments, statusOnly: name?.hasSuffix("_status") == true)
        case "cockpit_bulk_goal_resume", "cockpit_bulk_goal_resume_status":
            try bulkGoalResume(arguments, statusOnly: name?.hasSuffix("_status") == true)
        case "cockpit_project_create", "cockpit_project_create_status":
            try projectCreate(arguments, statusOnly: name?.hasSuffix("_status") == true)
        case "cockpit_project_update", "cockpit_project_update_status":
            try projectUpdate(arguments, statusOnly: name?.hasSuffix("_status") == true)
        case "cockpit_session_stop": try sessionStop(arguments)
        case "cockpit_session_stop_status": try sessionStopStatus(arguments)
        case "cockpit_project_lead_campaign_result": try MCPStdio.text(projectLeadCampaignResult(arguments))
        case "cockpit_orchestrator_task": try orchestratorTask(arguments)
        default: MCPStdio.text("Unbekanntes Cockpit-Werkzeug.", isError: true)
        }
    }
}
