import CockpitInboxFeature
import CoreDomain
import Foundation
import SessionInsightFeature

extension DelegationMCPServer {
    func projectUpdate(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        if let version = arguments["api_version"], (version as? Int) != 1 {
            throw ProjectUpdateError.invalid("api_version")
        }
        let caller = try projectUpdateCaller(arguments)
        let store = ProjectUpdateInbox(inbox: inbox)
        if statusOnly {
            return try projectUpdateReceipt(store.status(
                id: requiredMessageText(arguments, "request_id"), caller: caller,
            ))
        }
        let request = try ProjectUpdateRequest(
            id: requiredMessageText(arguments, "request_id"), caller: caller,
            projectID: requiredMessageText(arguments, "project_id"),
            name: arguments["name"] as? String,
            canonicalPath: arguments["canonical_path"] as? String,
            boardStartPaused: arguments["board_start_paused"] as? Bool,
            boardStartRules: arguments["board_start_rules"] as? String,
        )
        if let existing = try? store.status(id: request.id, caller: caller) {
            guard existing.request == request else { throw ProjectUpdateError.conflict }
            return try projectUpdateReceipt(existing)
        }
        guard try OrchestratorMessageInbox(inbox: inbox).caller(
            accountID: accountID, sessionID: caller.sessionID, threadID: caller.threadID, cwd: caller.cwd,
        ) == caller else { throw ProjectUpdateError.unavailable }
        try authorizeProjectUpdate(request, caller: caller, arguments: arguments)
        // Admission is not execution: the app repeats this authority check before the change.
        return try projectUpdateReceipt(store.submit(request))
    }

    /// Renaming a project is steering: an external agent needs the user's control setting and the
    /// token, and only an external operator may move the folder. A tile renames only its own project.
    private func authorizeProjectUpdate(
        _ request: ProjectUpdateRequest, caller: OrchestratorMessageCaller, arguments: [String: Any],
    ) throws {
        if !caller.isManaged {
            _ = try requireExternalAgent(caller, arguments: arguments, steering: true)
            return
        }
        guard request.canonicalPath == nil else { throw ProjectUpdateError.invalid("canonical_path") }
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let source = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
              source.mayControl, source.entry.id.lowercased() == caller.sessionID,
              source.entry.nativeThreadID == caller.threadID,
              source.entry.projectID.lowercased() == request.projectID,
              let accountID, source.entry.accountID?.lowercased() == accountID.lowercased() else {
            throw SessionControlRefusal.foreignTarget
        }
    }

    private func projectUpdateCaller(_ arguments: [String: Any]) throws -> OrchestratorMessageCaller {
        if arguments["external_agent_id"] != nil {
            let caller = try storedOrchestratorCaller(arguments)
            guard caller.externalAgentID != nil else { throw ProjectUpdateError.invalid("external_agent_id") }
            try requireExternalSourceThread(caller.threadID)
            return caller
        }
        guard let sessionID = arguments["source_session_id"] as? String,
              UUID(uuidString: sessionID) != nil else {
            throw ProjectUpdateError.invalid("source_session_id")
        }
        let caller = try storedOrchestratorCaller(arguments)
        guard caller.isManaged else { throw ProjectUpdateError.invalid("source_session_id") }
        return caller
    }

    private func projectUpdateReceipt(_ receipt: ProjectUpdateReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(receipt)
        var result = MCPStdio.text(
            String(bytes: data, encoding: .utf8) ?? "",
            isError: [.failed, .unknown].contains(receipt.phase),
        )
        result["structuredContent"] = try JSONSerialization.jsonObject(with: data)
        return result
    }
}

enum ProjectUpdateToolDefinitions {
    static var tools: [[String: Any]] {
        [tool(status: false), tool(status: true)]
    }

    private static func tool(status: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "api_version": ["type": "integer", "enum": [1], "default": 1],
            "request_id": ["type": "string", "format": "uuid"],
            "source_session_id": ["type": "string", "format": "uuid"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
            "source_thread_id": ["type": "string", "minLength": 1, "maxLength": 1024],
            "cwd": ["type": "string", "minLength": 1, "maxLength": 4096, "pattern": "^/"],
        ]
        if !status {
            properties["project_id"] = ["type": "string", "format": "uuid"]
            properties["name"] = ["type": "string", "minLength": 1, "maxLength": 200]
            properties["canonical_path"] = [
                "type": "string", "minLength": 1, "maxLength": 4096, "pattern": "^/",
                "description": "Neuer, bereits vorhandener Ordner des Projekts; nur externe Steuerung",
            ]
            // TC#309: lead only, explained in the tool description; length checked at admission (catalog budget).
            properties["board_start_paused"] = ["type": "boolean"]
            properties["board_start_rules"] = ["type": "string"]
        }
        var required = ["request_id", "source_thread_id", "cwd"]
        if !status {
            required += ["project_id"]
        }
        var schema = DelegationToolDefinitions.schema(properties: properties, required: required)
        schema["oneOf"] = [["required": ["source_session_id"]], ["required": ["external_agent_id"]]]
        return [
            "name": status ? "cockpit_project_update_status" : "cockpit_project_update",
            "description": status
                ? "Liest die eigene dauerhafte Quittung eines Projekt-Umbenennens oder -Verlegens."
                : "Benennt ein Projekt um und folgt optional seinem verschobenen Ordner (Session-Referenzen "
                + "und Worktrees in einer Transaktion). Der Lead "
                + "pausiert board-start (board_start_paused) oder setzt Pflichtvorgaben fürs Briefing "
                + "(board_start_rules, leer löscht). Steuerfreigabe und Token nötig; Cockpit-Sessions nur "
                + "eigenes Projekt, nie verlegen. Gleiche request_id und Inhalt: dieselbe Quittung.",
            "inputSchema": schema,
        ]
    }
}
