import Foundation

enum SchedulingToolDefinitions {
    static let operations = ["list", "get", "create", "update", "enable", "disable", "cancel", "run_once", "receipt"]
    static let instructions = """
    Cockpit-Zeitpläne verwenden ausschließlich den vorhandenen nativen Scheduler. Entdecke sie mit
    cockpit_schedule_list und lies Planrevision, authority_id, Originalbindung, Zeitzone und Runs mit
    cockpit_schedule_get. Erstellen/Ändern benutzt cockpit_schedule_create/update; enable/disable
    aktiviert/pausiert, cancel archiviert den Plan. cockpit_schedule_run_once fordert genau einen
    zusätzlichen kontrollierten Lauf über denselben Scheduler an. Es umgeht weder STOP noch Reserve,
    Rechte oder ursprüngliche Session-/Goal-/Account-/CWD-Bindung. Keine echten externen Testeffekte.
    Alle Requests nennen api_version:1, eine neue request_id pro Absicht und die bestätigte native
    Quelle. Technische Retries behalten ID, Inhalt und Bindung; cockpit_schedule_receipt liest den
    ursprünglichen Beleg. queued ist nur Aufnahme, applied nur die ausgewiesene Planwirkung;
    Runstatus und nativer Effektstatus bleiben separat. unknown niemals blind erneut senden.
    Beispiel einer Kalenderregel: {"kind":"daily","hour":9,"minute":0} mit time_zone:"Europe/Berlin".
    Beispiel einer einmaligen Regel: {"kind":"once","instant":"2026-10-16T08:00:00Z"}.
    Vor einer Mutation den Originalplan lesen; schedule_id, expected_revision und authority_id aus
    dessen Quittung übernehmen. Neue Inhalte/Ziele brauchen frische Autorität; kein alter Zielgrant.
    Sessions steuern ihre eigene feste Zielsession, gebundene Projektleads ihr Projekt und der
    tatsächlich konfigurierte Orchestrator seinen bestehenden Zuständigkeitsbereich. Externe Agenten
    nennen statt source_session_id/cwd external_agent_id, ihre native source_thread_id und das
    Steuer-Token (COCKPIT_CONTROL_TOKEN oder control_token); sie planen als Operator nur, solange
    „Externe Agenten dürfen Sessions steuern“ an ist. Rollentext erteilt keine Rechte. Die Quelle
    stammt aus cockpit_sessions, nicht aus geratenen Accountdaten.
    Der separate native Koordinator verwendet ausschließlich coordinator_source_id aus dem const
    seines eigenen Toolschemas, keine source_session_id. Account/Thread/CWD kommen aus seinem
    bestätigten Backend; optionale Angaben müssen exakt passen. Ohne target_session_id liefert seine
    Liste target_context:state:not_requested. Nur Scheduling akzeptiert diese Infrastrukturquelle.
    Neue Koordinatorrequests brauchen den aktuell zugelassenen ursprünglichen Nutzerchat samt nativer
    Request-/Prozess-/Generationbindung. Autoassessment, Summary, Agenteninformation, readOnly,
    startSession und eingeschränkte Requestexecutoren erhalten dadurch keine zusätzlichen Rechte.
    Nach Chatende bleibt die ursprüngliche Quittung lesbar; queued allein ist kein Ausführungsgrant.
    Erst der bestätigte dauerhafte SQL-Claim autorisiert run_once über das Chatende hinaus. Derselbe
    manualRequestID/Run bleibt auch nach Restart einmalig; aktuelle Planautorität, STOP, Reserve,
    Originalziel, Lease, Zeitfenster und ausdrückliches Cancel werden am nativen Effekt erneut geprüft.
    Beispieldefinition für einen berechtigten Projektlead:
    {"title":"Lokalen Stand prüfen",
    "instruction":"Prüfe ausschließlich den lokalen Projektstand; keine externen Aktionen.",
    "target":{"kind":"project","project_id":"<ursprüngliche Projekt-UUID>"},
    "rule":{"kind":"daily","hour":9,"minute":0},"time_zone":"Europe/Berlin","enabled":false}.
    Feste Sessionziele nennen zusätzlich session_id, account_id, provider, thread_id, original_cwd,
    goal_created_at, goal_objective_sha256 und goal_token_budget. list liefert target_context für
    die Quelle, mit target_session_id für ein anderes berechtigtes Ziel. Nur bei state:observed den
    vollständigen target übernehmen. unavailable belegt keine Goalabwesenheit. Codex bindet Erstellzeit,
    SHA-256 des exakten UTF-8-Zieltexts und Budget; Claude bindet den bestätigten Zieltext ohne erfundene
    Erstellzeit. Null-Zieltext belegt ausschließlich die frisch bestätigte Abwesenheit eines Goals.
    Das API ersetzt oder erzeugt kein Goal. Nach queued die gleiche request_id mit receipt abfragen;
    erst dessen angewandten Output verwenden, dann den gespeicherten Plan mit get frisch lesen.
    """

    static var tools: [[String: Any]] {
        tools(coordinatorSourceID: nil)
    }

    static func tools(coordinatorSourceID: String?) -> [[String: Any]] {
        operations.map { tool($0, coordinatorSourceID: coordinatorSourceID) }
    }

    private static func tool(_ operation: String, coordinatorSourceID: String?) -> [String: Any] {
        var (properties, required) = sourceFields(coordinatorSourceID)
        if !["list", "create", "receipt"].contains(operation) {
            properties["schedule_id"] = ["type": "string", "format": "uuid"]
            required.append("schedule_id")
        }
        if ["update", "enable", "disable", "cancel", "run_once"].contains(operation) {
            properties["expected_revision"] = ["type": "integer", "minimum": 0]
            properties["authority_id"] = ["type": "string", "format": "uuid"]
            required += ["expected_revision", "authority_id"]
        }
        if operation == "list" {
            properties["target_session_id"] = [
                "type": "string",
                "format": "uuid",
                "description": "Authorized target context; defaults to the caller",
            ]
            properties["include_archived"] = ["type": "boolean", "default": false]
            properties["limit"] = ["type": "integer", "minimum": 1, "maximum": 200, "default": 50]
            properties["offset"] = ["type": "integer", "minimum": 0, "default": 0]
        }
        if ["create", "update"].contains(operation) {
            properties["definition"] = definition
            required.append("definition")
        }
        return [
            "name": "cockpit_schedule_" + operation,
            // The full contract is in `instructions`; this suffix repeats on nine tools (ToolCatalogBudgetTests).
            "description": description(operation) + " v1; native/external source; STOP/reserve/binding stay; "
                + "unknown never replays; retries keep request_id+payload.",
            "inputSchema": DelegationToolDefinitions.schema(properties: properties, required: required),
        ]
    }

    private static func sourceFields(_ coordinatorSourceID: String?) -> ([String: Any], [String]) {
        var properties: [String: Any] = [
            "api_version": ["type": "integer", "const": 1],
            "request_id": ["type": "string", "format": "uuid", "description": "Stable for this exact intent"],
            "source_session_id": ["type": "string", "format": "uuid"],
            "coordinator_source_id": ["type": "string", "format": "uuid"],
            "source_thread_id": ["type": "string", "minLength": 1],
            "cwd": ["type": "string", "description": "Exact absolute caller directory"],
        ]
        var required = ["api_version", "request_id"]
        if let coordinatorSourceID {
            properties["coordinator_source_id"] = ["type": "string", "const": coordinatorSourceID]
            required.append("coordinator_source_id")
        } else {
            // A Cockpit session names source_session_id and cwd; an external agent its id and token instead.
            // Compact forms of the steering tools' fields: the catalog has no room for their descriptions.
            properties["external_agent_id"] = ["type": "string", "pattern": "^[A-Za-z0-9_-]{1,80}$"]
            properties["control_token"] = RuntimeControlToolDefinitions.controlTokenProperty
            required.append("source_thread_id")
        }
        return (properties, required)
    }

    private static var definition: [String: Any] {
        DelegationToolDefinitions.schema(properties: [
            "title": ["type": "string", "minLength": 1, "maxLength": 200],
            "instruction": ["type": "string", "minLength": 1, "maxLength": 16000],
            "target": target,
            "rule": rule,
            "time_zone": ["type": "string", "minLength": 1, "description": "IANA timezone, e.g. Europe/Berlin"],
            "starts_at": ["type": "string", "format": "date-time"],
            "ends_at": ["type": ["string", "null"], "format": "date-time"],
            "maximum_runs": ["type": ["integer", "null"], "minimum": 1],
            "stop_when_verified": ["type": "boolean", "default": false],
            "missed_policy": ["type": "string", "enum": ["skip", "latestOnce", "ask"], "default": "ask"],
            "delivery_window_seconds": ["type": "integer", "minimum": 0, "default": 300],
            "enabled": ["type": "boolean", "default": true],
            "execution": DelegationToolDefinitions.schema(properties: [
                "account_id": ["type": "string", "format": "uuid"],
                "provider": ["type": "string", "enum": ["codex", "claude", "deepseek", "antigravity"]],
                "model": ["type": "string", "minLength": 1],
                "reasoning_effort": ["type": "string", "minLength": 1],
            ], required: []),
        ], required: ["title", "instruction", "target", "rule", "time_zone"])
    }

    private static var target: [String: Any] {
        var session = DelegationToolDefinitions.schema(properties: [
            "kind": ["const": "session", "type": "string"],
            "project_id": ["type": "string", "format": "uuid"],
            "session_id": ["type": "string", "format": "uuid"],
            "account_id": ["type": "string", "format": "uuid"],
            "provider": ["type": "string", "enum": ["codex", "claude", "deepseek", "antigravity"]],
            "thread_id": ["type": "string", "minLength": 1],
            "original_cwd": ["type": "string", "minLength": 1],
            "goal_created_at": ["type": ["integer", "null"], "minimum": 1],
            "goal_objective_sha256": ["type": ["string", "null"], "pattern": "^[0-9a-f]{64}$"],
            "goal_token_budget": ["type": ["integer", "null"], "minimum": 1],
        ], required: [
            "kind",
            "project_id",
            "session_id",
            "account_id",
            "provider",
            "thread_id",
            "original_cwd",
            "goal_created_at",
            "goal_objective_sha256",
            "goal_token_budget",
        ])
        session["description"] = "Exact native target; null Goal fields mean observed absence, never an unknown Goal"
        let project = DelegationToolDefinitions.schema(properties: [
            "kind": ["const": "project", "type": "string"], "project_id": ["type": "string", "format": "uuid"],
        ], required: ["kind", "project_id"])
        let orchestrator = DelegationToolDefinitions.schema(properties: [
            "kind": ["const": "orchestrator", "type": "string"],
            "project_id": ["type": ["string", "null"], "format": "uuid"],
        ], required: ["kind", "project_id"])
        return ["oneOf": [session, project, orchestrator]]
    }

    private static var rule: [String: Any] {
        let fields: [String: [String: Any]] = [
            "instant": ["type": "string", "format": "date-time"],
            "seconds": ["type": "integer", "minimum": 60],
            "hour": ["type": "integer", "minimum": 0, "maximum": 23],
            "minute": ["type": "integer", "minimum": 0, "maximum": 59],
            "weekdays": [
                "type": "array",
                "minItems": 1,
                "uniqueItems": true,
                "items": ["type": "integer", "minimum": 1, "maximum": 7],
            ],
            "day": ["type": "integer", "minimum": 1, "maximum": 31],
        ]
        let variants = [
            "once": ["instant"],
            "interval": ["seconds", "instant"],
            "daily": ["hour", "minute"],
            "weekly": ["weekdays", "hour", "minute"],
            "monthly": ["day", "hour", "minute"],
        ]
        return [
            "oneOf": variants.keys.sorted().map { kind in
                let required = variants[kind] ?? []
                var properties = required.reduce(into: [String: Any]()) { $0[$1] = fields[$1] }
                properties["kind"] = ["type": "string", "const": kind]
                return DelegationToolDefinitions.schema(properties: properties, required: ["kind"] + required)
            },
        ]
    }
}

/// Kept outside the enum body (type_body_length); one sentence per operation.
private extension SchedulingToolDefinitions {
    static func description(_ operation: String) -> String {
        switch operation {
        case "list": "Lists authorized native schedules (paginated) with their original domain status."
        case "get": "Reads one authorized schedule and its persisted run/delivery receipts."
        case "create": "Creates a native schedule with fresh authority for this exact definition and destination."
        case "update": "Replaces an exact schedule revision's definition with fresh authority; history stays."
        case "enable": "Activates an exact schedule revision without changing its work or destination."
        case "disable": "Pauses an exact schedule revision; does not release STOP or change its Goal."
        case "cancel": "Archives an exact schedule revision and revokes future execution; no rollback of prior effects."
        case "run_once": "Claims one manual run through SchedulingController; admission is not native completion."
        default: "Reads this exact caller's durable request receipt; never retries an unknown effect."
        }
    }
}
