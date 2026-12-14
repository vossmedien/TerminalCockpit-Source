import Foundation

/// Schemas of `cockpit_runtime_switch` and `cockpit_session_goal` (and their status tools); the
/// arguments mirror the helper's `runtime-switch` and `session-goal` CLI options.
enum RuntimeControlToolDefinitions {
    static let externalRule = "A Cockpit session steers only itself. An external agent passes external_agent_id "
        + "and the user-issued token (COCKPIT_CONTROL_TOKEN or control_token); it steers any target only while "
        + "the Cockpit setting \"Externe Agenten dürfen Sessions steuern\" (default off) is on. "
        + "Without the token nothing is stored."

    static var externalAgentProperty: [String: Any] {
        [
            "type": "string", "minLength": 1, "maxLength": 80, "pattern": "^[A-Za-z0-9_-]+$",
            "description": "External agent (not a Cockpit session); declared identity",
        ]
    }

    static var tools: [[String: Any]] {
        [runtimeSwitch(status: false), runtimeSwitch(status: true), goal(status: false), goal(status: true)]
    }

    private static func base() -> [String: Any] {
        [
            "request_id": ["type": "string", "format": "uuid", "description": "New UUID; unchanged on retries"],
            "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
            "external_agent_id": externalAgentProperty,
            "control_token": controlTokenProperty,
        ]
    }

    static var controlTokenProperty: [String: Any] {
        // No description: the field repeats on every token-checked tool (catalog budget, ToolCatalogBudgetTests);
        // the name and `externalRule` say what it is, and a refusal for a missing token names the field.
        ["type": "string", "minLength": 1]
    }

    /// The other tools whose external path checks the control token (`controlAuthority` or a steering
    /// `requireExternalAgent`). Their schemas forbid extra fields, so without this a helper started
    /// without COCKPIT_CONTROL_TOKEN could never pass the token the refusal asks for.
    static let tokenCheckedTools: Set = [
        "cockpit_orchestrator_task", "cockpit_project_create", "cockpit_session_stop", "cockpit_session_stop_status",
        "cockpit_session_reopen", "cockpit_session_reopen_status", "cockpit_session_answer",
        "cockpit_session_answer_status", "cockpit_project_stop_release", "cockpit_project_stop_release_status",
        "cockpit_account_reserve", "cockpit_account_reserve_status", "cockpit_bulk_goal_resume",
        "cockpit_delegate_reconcile", "cockpit_session_project_move", "cockpit_tasks", "cockpit_inbox_decisions",
        "cockpit_inbox_action", "cockpit_inbox_action_status",
    ]

    /// Adds the optional `control_token` to every token-checked tool that does not declare it yet.
    static func offeringControlToken(_ tools: [[String: Any]]) -> [[String: Any]] {
        tools.map { tool in
            guard let name = tool["name"] as? String, tokenCheckedTools.contains(name),
                  var schema = tool["inputSchema"] as? [String: Any],
                  var properties = schema["properties"] as? [String: Any],
                  properties["control_token"] == nil else { return tool }
            properties["control_token"] = controlTokenProperty
            schema["properties"] = properties
            var tool = tool
            tool["inputSchema"] = schema
            return tool
        }
    }

    private static func runtimeSwitch(status: Bool) -> [String: Any] {
        var properties = base()
        var required = ["request_id", "cwd"]
        if !status {
            properties["session"] = [
                "type": "string",
                "description": "Tile ID (full or as cockpit_sessions shows it), or "
                    + "alle | leads | orchestrator",
            ]
            properties["provider"] = ["type": "string", "enum": ["codex", "claude", "deepseek", "antigravity"]]
            properties["account"] = ["type": "string", "format": "uuid"]
            properties["model"] = ["type": "string", "minLength": 1]
            properties["reasoning"] = ["type": "string", "minLength": 1]
            properties["fast"] = ["type": "boolean", "description": "orchestrator: Fast mode"]
            properties["pause"] = ["type": "boolean", "description": "orchestrator: true pauses, false resumes"]
            properties["release_session_latch"] = [
                "type": "boolean",
                "description": "Exact tile only: release its own manual stop before the switch; never a project stop.",
            ]
            properties["cancel"] = [
                "type": "boolean",
                "description": "With session alle and no other change: ends every running batch. Tiles not "
                    + "yet begun are skipped; a tile already switching finishes.",
            ]
            required.append("session")
        }
        return [
            "name": status ? "cockpit_runtime_switch_status" : "cockpit_runtime_switch",
            "description": status
                ? "Reads a runtime switch receipt: queued, done (applied/total, lines) or unknown."
                : "Queues a provider/account/model/reasoning switch via the app path of the helper's "
                + "runtime-switch. Missing fields keep each session's value; permissions never change. "
                + "A lead may also switch its own linked worker by tile ID, without release_session_latch; the "
                + "app checks the link (another lead's worker: FOREIGN_TARGET). "
                + "queued is acceptance only; unknown never replays. " + externalRule,
            "inputSchema": DelegationToolDefinitions.schema(properties: properties, required: required),
        ]
    }

    private static func goal(status: Bool) -> [String: Any] {
        var properties = base()
        let required = ["request_id", "cwd"]
        if !status {
            properties["session"] = [
                "type": "string",
                "description": "Tile ID (full, or the short form cockpit_sessions shows); "
                    + "omit it for your own tile",
            ]
            properties["goal"] = ["type": "string", "minLength": 1, "description": "Goal condition; not with clear"]
            properties["clear"] = [
                "type": "boolean",
                "description": "End the tile's native goal instead of setting one; history stays",
            ]
            properties["reason"] = ["type": "string", "minLength": 1, "description": "Why the goal ends (with clear)"]
            properties["discard_draft"] = [
                "type": "boolean",
                "description": "Discard a draft in the tile's input line before the goal goes in; "
                    + "never implied. Otherwise a draft fails the receipt (draft_in_input).",
            ]
        }
        return [
            "name": status ? "cockpit_session_goal_status" : "cockpit_session_goal",
            "description": status
                ? "Reads a session goal receipt: queued, done (applied/total, lines), failed (reason, open "
                + "dialog: nothing was entered) or unknown."
                : "Queues a goal for one tile as if typed there (helper's session-goal path), "
                + "or with clear and reason ends its native goal (Claude /goal clear, "
                + "Codex complete). A lead may also end its own workers' goals. queued is acceptance only; "
                + "unknown never replays. " + externalRule,
            "inputSchema": DelegationToolDefinitions.schema(properties: properties, required: required),
        ]
    }
}
