import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func sessionProjectMove(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        let caller = try storedOrchestratorCaller(arguments)
        let store = SessionProjectMoveInbox(inbox: inbox)
        if statusOnly {
            let receipt = try store.status(id: requiredMessageText(arguments, "request_id"))
            guard receipt.request.caller == caller else { throw SessionProjectMoveInboxError.notFound }
            return try projectMoveResult(receipt)
        }
        guard let object = arguments["move"] as? [String: Any], JSONSerialization.isValidJSONObject(object) else {
            throw SessionProjectMoveInboxError.invalid("move")
        }
        let move = try SessionProjectMoveCommand.decodeMove(JSONSerialization.data(withJSONObject: object))
        let request = try SessionProjectMoveControlRequest(move: move, caller: caller)
        let existing: SessionProjectMoveReceipt?
        do {
            existing = try store.status(id: request.id)
        } catch SessionProjectMoveInboxError.notFound {
            existing = nil
        }
        if let existing {
            guard existing.request.caller == caller else { throw SessionProjectMoveInboxError.notFound }
            guard existing.request.hasSameIntent(as: request) else { throw SessionProjectMoveInboxError.conflict }
            return try projectMoveResult(existing)
        }
        try authorizeProjectMoveCaller(caller, move: move, arguments: arguments)
        // Admission is not execution: the app rechecks the same source, permissions and authority.
        return try projectMoveResult(store.submit(request))
    }

    private func authorizeProjectMoveCaller(
        _ caller: OrchestratorMessageCaller, move: SessionProjectMoveRequest, arguments: [String: Any],
    ) throws {
        let authority = try controlAuthority(arguments)
        guard authority.allows(target: move.source.sessionID.rawValue.uuidString) else {
            throw SessionControlRefusal.foreignTarget
        }
        switch authority {
        case let .managedSelf(sessionID):
            guard caller.isManaged, caller.sessionID == sessionID,
                  caller.threadID == move.source.threadID,
                  UUID(uuidString: caller.accountID) == move.source.runtime.accountID.rawValue,
                  let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
                  let native = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
                  native.matchesNativeSource(caller),
                  native.entry.projectID.lowercased() == move.source.projectID.rawValue.uuidString.lowercased(),
                  native.entry.workingDirectory == move.source.workingDirectory else {
                throw SessionControlRefusal.unboundCaller
            }
        case let .externalOperator(agentID):
            guard caller.sessionID == OrchestratorMessageCaller.externalPrefix + agentID.lowercased() else {
                throw SessionControlRefusal.invalidAgent
            }
        }
    }

    private func projectMoveResult(_ receipt: SessionProjectMoveReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(receipt)
        var result = MCPStdio.text(
            String(bytes: data, encoding: .utf8) ?? "", isError: [.refused, .unknown].contains(receipt.phase),
        )
        result["structuredContent"] = try JSONSerialization.jsonObject(with: data)
        return result
    }
}

enum SessionProjectMoveToolDefinitions {
    static var tools: [[String: Any]] {
        [tool(status: false), tool(status: true)]
    }

    private static func tool(status: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "source_session_id": ["type": "string", "format": "uuid"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
            "source_thread_id": ["type": "string", "minLength": 1, "maxLength": 1024],
            "cwd": path,
        ]
        var required = ["source_thread_id", "cwd"]
        if status {
            properties["request_id"] = uuid; required.append("request_id")
        } else {
            properties["move"] = move; required.append("move")
        }
        var schema = DelegationToolDefinitions.schema(properties: properties, required: required)
        schema["oneOf"] = [["required": ["source_session_id"]], ["required": ["external_agent_id"]]]
        return [
            "name": status ? "cockpit_session_project_move_status" : "cockpit_session_project_move",
            "description": status ? "Reads the exact caller's durable project-move receipt, including after app stop."
                : "Queues an exact existing-session project/CWD move. Keeps session, account, provider, model, "
                + "permissions, native thread and Goal; never creates a replacement session. Managed callers "
                + "may move only themselves. External callers require the existing operator-control setting. "
                + "Same move.id and full binding on retry; queued is admission only, unknown never replays. "
                + "The app renews authorization before any effect. Native provider support is checked there.",
            "inputSchema": schema,
        ]
    }

    private static var uuid: [String: Any] {
        ["type": "string", "format": "uuid"]
    }

    private static var path: [String: Any] {
        ["type": "string", "minLength": 1, "maxLength": 4096, "pattern": "^/", "description": "Exact absolute path"]
    }

    /// Matches the existing CoreDomain identifier Codable representation; never invents another binding.
    private static var identifier: [String: Any] {
        DelegationToolDefinitions.schema(properties: ["rawValue": uuid], required: ["rawValue"])
    }

    private static var move: [String: Any] {
        DelegationToolDefinitions.schema(
            properties: ["id": uuid, "source": source, "destination": destination],
            required: ["id", "source", "destination"],
        )
    }

    private static var source: [String: Any] {
        DelegationToolDefinitions.schema(properties: [
            "sessionID": identifier, "projectID": identifier, "historyAccountID": identifier,
            "threadID": ["type": "string", "minLength": 1, "maxLength": 1024],
            "workingDirectory": path, "runtime": runtime, "permissions": permissions,
            "memory": DelegationToolDefinitions.schema(properties: [
                "scope": ["type": "string", "enum": ["disabled", "global", "project"]],
                "approvedRootPath": path, "ownerAccountID": identifier,
            ], required: ["scope"]),
        ], required: [
            "sessionID",
            "projectID",
            "historyAccountID",
            "threadID",
            "workingDirectory",
            "runtime",
            "permissions",
            "memory",
        ])
    }

    private static var destination: [String: Any] {
        DelegationToolDefinitions.schema(properties: [
            "projectID": identifier, "projectPath": path, "workingDirectory": path,
        ], required: ["projectID", "projectPath", "workingDirectory"])
    }

    private static var runtime: [String: Any] {
        DelegationToolDefinitions.schema(properties: [
            "provider": ["type": "string", "minLength": 1], "accountID": identifier,
            "model": ["type": "string", "minLength": 1], "reasoningEffort": ["type": ["string", "null"]],
        ], required: ["provider", "accountID", "model"])
    }

    private static var permissions: [String: Any] {
        DelegationToolDefinitions.schema(properties: [
            "sandboxMode": ["type": "string", "enum": CodexSandboxMode.allCases.map(\.rawValue)],
            "approvalPolicy": ["type": "string", "enum": CodexApprovalPolicy.allCases.map(\.rawValue)],
        ], required: ["sandboxMode", "approvalPolicy"])
    }
}
