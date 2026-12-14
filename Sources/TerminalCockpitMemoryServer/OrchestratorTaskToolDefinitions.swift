import Foundation

/// A user-authorized task through a confirmed external operator, plus the shared receipt reader.
/// Kept out of `DelegationToolDefinitions` so each definition file stays within the project limits.
enum OrchestratorTaskToolDefinitions {
    static var tool: [String: Any] {
        [
            "name": "cockpit_orchestrator_task",
            "description": "Nutzerauftrag an den Orchestrator über einen bestätigten externen Operator. Nur mit "
                + "user_authorized=true und der Freigabe „Externe Agenten dürfen Sessions steuern“; der "
                + "Orchestrator führt den Auftrag mit Aktionen aus und antwortet. Die Lead-Abnahme bleibt beim Lead. "
                + "COCKPIT_NOT_RUNNING ist vorübergehend: gleiche request_id später erneut. "
                + "Gleiche request_id und Inhalt: dieselbe Quittung; queued ist nur Aufnahme. Bei unknown nicht "
                + "erneut senden. Externe Agenten nennen external_agent_id und das Steuertoken (control_token "
                + "oder COCKPIT_CONTROL_TOKEN); ihr Helper muss außerhalb jeder Kachel laufen.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "request_id": ["type": "string", "format": "uuid"],
                    "source_thread_id": ["type": "string", "minLength": 1],
                    "cwd": [
                        "type": "string",
                        "description": "Exakter absoluter Arbeitsordner des externen Agenten",
                    ],
                    "external_agent_id": [
                        "type": "string", "minLength": 1, "maxLength": 80, "pattern": "^[A-Za-z0-9_-]+$",
                        "description": "Erklärte externe Identität; keine zusätzlichen Rechte",
                    ],
                    "message": [
                        "type": "string", "minLength": 1, "maxLength": 3000,
                        "description": "Kurzer Nutzerauftrag; Belege als lokale Dateiverweise angeben",
                    ],
                    "user_authorized": [
                        "type": "boolean",
                        "description": "Muss true sein: der Nutzer hat diese externe "
                            + "Auftragsschnittstelle ausdrücklich freigegeben. "
                            + "Ohne diese Bestätigung wird nichts gesendet.",
                    ],
                    "control_token": RuntimeControlToolDefinitions.controlTokenProperty,
                ],
                "required": [
                    "request_id", "source_thread_id", "cwd", "external_agent_id", "message", "user_authorized",
                ],
                "additionalProperties": false,
            ],
        ]
    }

    static var status: [String: Any] {
        [
            "name": "cockpit_orchestrator_status",
            "description": "Liest nur die eigene gebundene Nachrichtenquittung: "
                + "queued, sending, answered, failed oder unknown. unknown niemals blind erneut senden.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "request_id": ["type": "string", "format": "uuid"],
                    "source_session_id": ["type": "string", "format": "uuid"],
                    "external_agent_id": [
                        "type": "string", "minLength": 1, "maxLength": 80, "pattern": "^[A-Za-z0-9_-]+$",
                    ],
                    "source_thread_id": ["type": "string", "minLength": 1],
                    "cwd": ["type": "string"],
                ],
                "required": ["request_id", "source_thread_id", "cwd"],
                "additionalProperties": false,
                "oneOf": [["required": ["source_session_id"]], ["required": ["external_agent_id"]]],
            ],
        ]
    }
}
