import CockpitInboxFeature
import ProjectFeature

extension DelegationToolDefinitions {
    static var directProjectCreateTools: [[String: Any]] {
        [projectCreateTool, projectCreateStatusTool]
    }

    private static var projectCreateTool: [String: Any] {
        [
            "name": "cockpit_project_create",
            "description": "Legt oder registriert einen ausdrücklich benannten Projektordner. "
                + "Eine Session nennt ihren gespeicherten direkten Nutzerauftrag (user_request_id). Externe Agenten "
                + "geben statt source_session_id external_agent_id an, ohne user_request_id; das gilt nur, solange "
                + "der Nutzer „Externe Agenten dürfen Sessions steuern“ erlaubt. lead_task startet danach den "
                + "Projektlead mit diesem ersten Auftrag. queued ist keine Anlage.",
            "inputSchema": projectCreateSchema(status: false),
        ]
    }

    private static var projectCreateStatusTool: [String: Any] {
        [
            "name": "cockpit_project_create_status",
            "description": "Liest die eigene dauerhafte Projektanlage-Quittung. unknown niemals erneut senden.",
            "inputSchema": projectCreateSchema(status: true),
        ]
    }

    private static func projectCreateSchema(status: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "request_id": ["type": "string", "format": "uuid"],
            "source_session_id": ["type": "string", "format": "uuid"],
            "external_agent_id": ["type": "string", "pattern": "^[A-Za-z0-9_-]{1,80}$"],
            "source_thread_id": ["type": "string", "minLength": 1],
            "cwd": ["type": "string"],
        ]
        var required = ["request_id", "source_thread_id", "cwd"]
        if !status {
            properties["user_request_id"] = ["type": "string", "format": "uuid"]
            properties["path"] = [
                "type": "string", "minLength": 1,
                "description": "Relativ zur Projektwurzel, z. B. Apps/Apple/macOS/MeinProjekt; "
                    + "absolute Pfade werden abgelehnt.",
            ]
            properties["register_existing"] = ["type": "boolean", "default": false]
            properties["lead_task"] = [
                "type": "string", "minLength": 1, "maxLength": DirectProjectCreateRequest.maximumLeadTaskLength,
            ]
            required += ["path"]
        }
        return schema(properties: properties, required: required)
    }
}
