import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

enum DelegationToolDefinitions {
    static var tools: [[String: Any]] {
        MessageAttachments.offering(RuntimeControlToolDefinitions.offeringControlToken(catalog))
    }

    private static var catalog: [[String: Any]] {
        [
            delegateTool,
            delegationStatusTool,
            DelegationReconcileToolDefinitions.tool,
            reportTool,
            projectLeadCampaignResultTool,
            orchestratorMessageTool,
            OrchestratorTaskToolDefinitions.tool,
            OrchestratorTaskToolDefinitions.status,
        ]
            + directProjectCreateTools + SessionInsightToolDefinitions.tools + SessionStopToolDefinitions.tools
            + SessionReopenToolDefinitions.tools + RuntimeControlToolDefinitions.tools
            + SessionDialogToolDefinitions.tools + AccountReserveToolDefinitions.tools
            + BulkGoalResumeToolDefinitions.tools + [CompletionToolDefinitions.tool]
            + SessionProjectMoveToolDefinitions.tools + InboxDecisionToolDefinitions.tools
            + ProjectUpdateToolDefinitions.tools + [LeadDecisionToolDefinitions.tool]
            + [DelegateCancelToolDefinitions.tool] + ReleaseChannelToolDefinitions.tools
            + [HistorySearchToolDefinitions.tool, WaitForToolDefinitions.tool, BoardStatusToolDefinitions.tool]
    }

    private static var orchestratorMessageTool: [String: Any] {
        [
            "name": "cockpit_orchestrator_message",
            "description": "Agenteninfo an den Orchestrator, kein Nutzerauftrag; er antwortet nur lesend, gibt nichts "
                + "weiter. Gleiche request_id und Inhalt: dieselbe Quittung; queued ist nur Aufnahme. Handoffs: "
                + "cockpit_delegate; Info an einen Lead: cockpit_note mit target_project_id + target_lead_binding_id. "
                + "Externe Agenten nennen external_agent_id; ihr Helper muss außerhalb jeder Kachel laufen. "
                + "COCKPIT_NOT_RUNNING, SOURCE_UNAVAILABLE (kein Verbraucher) und ORCHESTRATOR_THREAD_NOT_LOADED "
                + "sind vorübergehend: gleiche request_id später erneut.",
            "inputSchema": orchestratorSchema(message: true),
        ]
    }

    private static var delegateTool: [String: Any] {
        [
            "name": "cockpit_delegate",
            "description": """
            Startet direkt einen Worker im Projekt (eigene Session, Goal, Git-Worktree) für einen gebundenen \
            Projektlead; andere Quellen laufen über den Orchestrator. Dateiüberlappungen warten; allow_overlap \
            erlaubt Sofortstart. Externe lesen das Ergebnis mit cockpit_delegation_status; es kommt keine Nachricht.
            """,
            "inputSchema": schema(
                properties: [
                    "task": ["type": "string", "description": "Vollständiger Auftrag an den Worker"],
                    "acceptance_criteria": list("Prüfbare Abnahmekriterien; fertig, wenn alle belegt sind"),
                    "owned_files": list("Repo-Pfade (Datei, Ordner/ oder Glob), die nur dieser Worker ändern darf"),
                    "non_goals": list("Was der Worker ausdrücklich nicht tut (leere Liste, wenn nichts)"),
                    "context_files": list(
                        "Optional: Dateien, die der Worker zuerst lesen soll (Pflichtquellen neben owned_files)",
                    ),
                    "check_budget": [
                        "type": "string",
                        "description": "Prüftiefe; leer = aus Risiko abgeleitet. "
                            + "Max. \(CheckDepth.maximumReviewRounds) Review-Runden.",
                    ],
                    "stop_condition": [
                        "type": "string", "description": "Wann der Worker aufhört und meldet, auch ohne Erfolg",
                    ],
                    "provider": [
                        "type": "string", "enum": ["auto", "deepseek", "codex", "claude", "opencode", "antigravity"],
                        "description": "Anbieter; auto wählt das Cockpit. opencode: gratis, nie in Kundenprojekten",
                    ],
                    "reason": ["type": "string", "description": "Warum abgeben (z. B. Kosten, Parallelität)"],
                    "target_project": [
                        "type": "string",
                        "description": "Absoluter Ordner eines registrierten Projekts für den Worker (z. B. aus einem "
                            + "Chat); leer = eigenes Projekt. Extern: gilt statt cwd, sonst Ablehnung",
                    ],
                    "cwd": ["type": "string", "description": "Dein aktuelles Arbeitsverzeichnis (absoluter Pfad)"],
                    "account": [
                        "type": "string",
                        "description": "Konto (UUID/Alias); exakt verwendet, sonst Ablehnung",
                    ],
                    "model": [
                        "type": "string",
                        "description": "Kanonische model-ID oder Anzeigename; leer = Cockpit-Wahl. "
                            + "Leads: nur mit model_reason.",
                    ],
                    "model_reason": [
                        "type": "string",
                        "description": "Fachlicher Grund für model (ohne ihn routet das Cockpit nach task_class).",
                    ],
                    "reasoning_effort": [
                        "type": "string",
                        "description": "Denkstufe (medium/high/xhigh); leer >= medium. Allein keine Modellwahl.",
                    ],
                    "task_class": [
                        "type": "string", "enum": DelegationTaskClass.allCases.map(\.rawValue),
                        "description": "mechanical | routine | demanding; "
                            + "Cockpit wählt Anbieter, Modell & Stufe via Jev.",
                    ],
                    "placement": [
                        "type": "string", "enum": DelegationPlacement.allCases.map(\.rawValue),
                        "description": "local = nur dieser Mac; auto = Cockpit-Regel; Unbekanntes abgelehnt",
                    ],
                    "goal": [
                        "type": "string",
                        "description": "Eigenes Ziel des Workers; nötig für externe Aufträge ohne Orchestratorplan",
                    ],
                    "continues": [
                        "type": "string", "minLength": 1, "maxLength": 64, "pattern": "^[A-Za-z0-9-]+$",
                        "description": "Frühere delegation_id derselben Linie "
                            + "(nach 2× changesRequested höhere Klasse).",
                    ],
                    "plan_first": [
                        "type": "boolean", "description": "true: zuerst Plan im nativen Plan-Modus vorlegen.",
                    ],
                    "agent_mode": [
                        "type": "string", "enum": NativeAgentMode.allCases.map(\.rawValue),
                        "description": "Nativer Modus (teamwork nutzt bei agy [skip-interview])",
                    ],
                    "plan_id": [
                        "type": "string", "minLength": 1, "maxLength": 80, "pattern": "^[A-Za-z0-9_-]+$",
                        "description": "Plan des Leads (ab 2 Teilen Pflicht); max. 12 Kriterien, 24 Dateien.",
                    ],
                    "depends_on": [
                        "type": "array", "maxItems": 12, "uniqueItems": true,
                        "items": ["type": "string"],
                        "description": "Vorgänger-delegation_id (Start erst nach Lead-Abnahme).",
                    ],
                    "external_agent_id": [
                        "type": "string", "minLength": 1, "maxLength": 80, "pattern": "^[A-Za-z0-9_-]+$",
                        "description": "Nur für Agenten außerhalb des Cockpits: erklärte Identität ohne zusätzliche "
                            + "Rechte; cwd exakt ein registrierter Projektordner, Start nach Freigaberegel",
                    ],
                    "keep_acceptance": [
                        "type": "boolean",
                        "description": "Nur extern: true = du nimmst selbst ab und integrierst, der Projekt-Lead nicht",
                    ],
                    "ticket": DelegationMCPServer.ticketProperty,
                    "tickets": DelegationMCPServer.ticketsProperty,
                    "execution_mode": DelegationMCPServer.executionModeProperty,
                    "allow_overlap": DelegationMCPServer.allowOverlapProperty,
                    // Own native source, checked against the lead binding (schema refusal 28.10.2026 without).
                    "source_session_id": ["type": "string", "format": "uuid"],
                    "source_thread_id": sourceThreadProperty,
                    "source_account_id": ["type": "string", "format": "uuid"],
                ].merging(interfaceProperties) { current, _ in current },
                required: ["task", "acceptance_criteria", "owned_files", "non_goals", "stop_condition"],
            ),
        ]
    }
}

private extension DelegationToolDefinitions {
    private static var reportTool: [String: Any] {
        [
            "name": "cockpit_report",
            "description": """
            Meldet als Worker das Ergebnis genau einmal an die anfragende Session: Status, Ort, nächster Schritt. \
            Die dauerhafte Annahme ist die Rückgabe; zugestellt wird sie, sobald die Eingabe des Empfängers frei ist.
            """,
            "inputSchema": schema(
                properties: [
                    "delegation_id": ["type": "string", "description": "ID aus dem Auftrag"],
                    "status": [
                        "type": "string", "enum": DelegationOutcome.allCases.map(\.rawValue),
                        "description": "erfolg: Abnahmekriterien belegt; fehler: gescheitert; "
                            + "zeitueberschreitung: Budget oder Zeit erschöpft; abbruch: Stop-Bedingung oder Nutzer",
                    ],
                    "summary": [
                        "type": "string",
                        "description": "Was erledigt ist, Commits, offene Punkte und wie es geprüft wurde. "
                            + DelegationContract.reportClosingInstruction,
                    ],
                    "path": ["type": "string", "description": "Worktree, Branch oder Datei mit dem Ergebnis"],
                    "next_step": ["type": "string", "description": "Nächster Schritt für die anfragende Session"],
                    "hints": list("Optionale kurze Kann-Hinweise, keine Blocker; zählen nie als changesRequested"),
                    "completes_ticket": ["type": "boolean", "description": DelegationContract.completesTicketField],
                    "patch_paths": list(
                        "Optional (TC#386): Repo-Pfade, die ein mitgelieferter .patch/.diff ändert; erscheinen "
                            + "als Hinweis „patch_paths: …“ im Bericht",
                    ),
                    "ticket_results": [
                        "type": "array",
                        "description": "Welle: [{ticket,status,evidence}]",
                        "items": [
                            "type": "object",
                            "properties": [
                                "ticket": ["type": "string"],
                                "status": ["type": "string", "enum": ["erfolg", "offen", "blockiert"]],
                                "evidence": ["type": "string"],
                            ],
                            "required": ["ticket", "status", "evidence"],
                        ],
                    ],
                ],
                required: ["delegation_id", "status", "summary", "path", "next_step"],
            ),
        ]
    }

    private static func list(_ description: String) -> [String: Any] {
        ["type": "array", "items": ["type": "string"], "description": description]
    }

    private static var delegationStatusTool: [String: Any] {
        [
            "name": "cockpit_delegation_status",
            "description": """
            Liest die Quittung eines Auftrags (received, approved, declined, started, unknown, reported, \
            forwarded = an den Projekt-Lead übergeben, ended = Session weg, kein Bericht, oder failed_start = \
            Worker hat seinen Auftrag nachweislich nie erhalten, neu senden erlaubt) mit Session, \
            Thread, Modell und Ziel, sobald beobachtet. external_agent_id nur für externe Aufträge; ohne sie die \
            Quittung des Auftrags einer Session. hostWait bei approved: eingereiht, startet von selbst. \
            waitingFor bei received: Wartegrund; dependencies: Stand jedes Vorgängers; stalled: warum der Auftrag \
            nicht von selbst weiterkommt. unknown und ended niemals blind erneut senden.
            """,
            "inputSchema": schema(
                properties: [
                    "delegation_id": ["type": "string", "description": "ID aus der Antwort von cockpit_delegate"],
                    "external_agent_id": [
                        "type": "string", "minLength": 1, "maxLength": 80, "pattern": "^[A-Za-z0-9_-]+$",
                    ],
                ],
                required: ["delegation_id"],
            ),
        ]
    }

    private static var projectLeadCampaignResultTool: [String: Any] {
        [
            "name": "cockpit_project_lead_campaign_result",
            "description": "Nur für einen gebundenen Projekt-Lead in einem Cockpit-Projektlauf: meldet nach allen "
                + "Worker-Rückgaben genau ein dauerhaftes Ergebnis. "
                + "Die IDs müssen unverändert aus dem Lead-Auftrag stammen.",
            "inputSchema": schema(
                properties: [
                    "campaign_request_id": ["type": "string", "format": "uuid"],
                    "delivery_id": ["type": "string", "format": "uuid"],
                    "project_id": ["type": "string", "format": "uuid"],
                    "campaign_instruction_intent_id": ["type": "string", "minLength": 1],
                    "result_instruction_intent_id": ["type": "string", "minLength": 1],
                    "cwd": ["type": "string", "description": "Eigener absoluter Session-Arbeitsordner"],
                    "status": ["type": "string", "enum": DelegationOutcome.allCases.map(\.rawValue)],
                    "summary": ["type": "string", "minLength": 1],
                    "path": ["type": "string", "minLength": 1],
                    "next_step": ["type": "string", "minLength": 1],
                ],
                required: [
                    "campaign_request_id",
                    "delivery_id",
                    "project_id",
                    "campaign_instruction_intent_id",
                    "result_instruction_intent_id",
                    "cwd",
                    "status",
                    "summary",
                    "path",
                    "next_step",
                ],
            ),
        ]
    }

    static func orchestratorSchema(message: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "request_id": ["type": "string", "format": "uuid"],
            "source_session_id": ["type": "string", "format": "uuid"],
            "external_agent_id": [
                "type": "string", "minLength": 1, "maxLength": 80, "pattern": "^[A-Za-z0-9_-]+$",
                "description": "Für externe, unregistrierte Agenten statt source_session_id; erklärte Identität",
            ],
            "source_thread_id": ["type": "string", "minLength": 1],
            "cwd": ["type": "string", "description": "Exakter absoluter Session-Arbeitsordner"],
        ]
        var required = ["request_id", "source_thread_id", "cwd"]
        if message {
            properties["message"] = [
                "type": "string", "minLength": 1, "maxLength": 3000,
                "description": "Kurzes Briefing; umfangreiche Belege als lokale Dateiverweise angeben",
            ]
            required.append("message")
        }
        var result = schema(properties: properties, required: required)
        result["oneOf"] = [["required": ["source_session_id"]], ["required": ["external_agent_id"]]]
        return result
    }
}
