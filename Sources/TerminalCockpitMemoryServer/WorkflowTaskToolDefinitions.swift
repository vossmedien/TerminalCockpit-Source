import Foundation

/// One public tool keeps reads, durable archive requests and their caller-bound status together.
enum WorkflowTaskToolDefinitions {
    static var tool: [String: Any] {
        [
            "name": "cockpit_tasks",
            "description": "Workflow-Aufträge des Projekts (Quelle wie Desktop/iOS), getrennt von nativen "
                + "Session-Schritten. list liest (projectNames, firstPrompt, sessionCreatedAt). archive archiviert "
                + "nur die Projektion eines frisch bestätigten, unveränderten vollständigen nativen Goals ohne "
                + "offene Arbeit; keine Goaländerung, keine Fachabnahme; Bindung und Revisionen aus list exakt "
                + "übernehmen. status liest die eigene Quittung; queued ist keine Archivierung, unknown nie "
                + "automatisch neu senden. archive_orphaned archiviert umkehrbar mit Grund und Audit Aufgaben "
                + "geschlossener oder gelöschter Kacheln ohne Prozess (presence=orphaned), ohne task_ids alle des "
                + "Projekts, nie offene, laufende oder an den Lead übergebene; unarchive stellt sie wieder her. "
                + "close_stalled schließt stalled_delegations aus task_ids ohne Ergebnis ab. "
                + RuntimeControlToolDefinitions.externalRule,
            "inputSchema": [
                "type": "object", "additionalProperties": false,
                "properties": properties,
                "required": ["cwd"],
                "allOf": [
                    [
                        "if": ["properties": ["action": ["const": "archive"]], "required": ["action"]],
                        "then": [
                            "required": [
                                "request_id", "source_thread_id", "task_id", "project_id", "session_id", "account_id",
                                "thread_id", "contract_revision", "source_revision", "goal_created_at",
                                "goal_objective",
                                "reason",
                            ],
                        ],
                    ],
                    [
                        "if": [
                            "properties": ["action": ["enum": ["archive_orphaned", "unarchive", "close_stalled"]]],
                            "required": ["action"],
                        ],
                        "then": ["required": ["request_id", "source_thread_id", "project_id", "reason"]],
                    ],
                    [
                        "if": ["properties": ["action": ["const": "status"]], "required": ["action"]],
                        "then": ["required": ["request_id", "source_thread_id"]],
                    ],
                ],
            ] as [String: Any],
        ]
    }

    private static var properties: [String: Any] {
        var values: [String: Any] = [
            "action": [
                "type": "string",
                "enum": ["list", "archive", "archive_orphaned", "unarchive", "close_stalled", "status"],
                "default": "list",
            ],
            "task_ids": ["type": "array", "items": ["type": "string"], "maxItems": 1000],
            "scope": ["type": "string", "enum": ["project", "all"], "default": "project"],
            "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
            "include_archived": ["type": "boolean", "default": false],
            "include_assignments": ["type": "boolean", "default": false],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
            "goal_created_at": ["type": "integer", "minimum": 1],
            "source_revision": ["type": ["string", "null"]],
        ]
        for key in [
            "request_id", "source_session_id", "source_thread_id", "task_id", "project_id", "session_id",
            "account_id", "thread_id", "contract_revision", "goal_objective", "reason",
        ] {
            values[key] = ["type": "string"]
        }
        return values
    }
}
