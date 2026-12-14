import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func sessionReopen(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        if arguments["external_agent_id"] != nil {
            return try externalSessionReopen(arguments, statusOnly: statusOnly)
        }
        guard let source = arguments["source_session_id"] as? String, UUID(uuidString: source) != nil else {
            throw DelegationToolError.invalid("source_session_id")
        }
        let caller = try storedOrchestratorCaller(arguments)
        let store = SessionReopenInbox(inbox: inbox)
        let id = try requiredMessageText(arguments, "request_id")
        if statusOnly {
            let receipt = try store.status(id: id)
            guard receipt.request.caller == caller else { throw SessionReopenInboxError.notFound }
            return try reopenResult(receipt)
        }
        if let release = arguments["release_session_latch"], !(release is Bool) {
            throw DelegationToolError.invalid("release_session_latch")
        }
        if let delegation = arguments["delegation_id"], !(delegation is String) {
            throw DelegationToolError.invalid("delegation_id")
        }
        let request = try admitted(arguments) { origin in
            try SessionReopenRequest(
                id: id, sessionID: requiredMessageText(arguments, "session_id"),
                accountID: requiredMessageText(arguments, "account_id"),
                expectedThreadID: requiredMessageText(arguments, "thread_id", trim: false),
                expectedWorkingDirectory: requiredMessageText(arguments, "original_cwd", trim: false),
                releaseSessionLatch: arguments["release_session_latch"] as? Bool ?? false,
                caller: caller, delegationID: arguments["delegation_id"] as? String, origin: origin,
            )
        }.request
        do {
            let receipt = try store.status(id: id)
            guard receipt.request.hasSameIntent(as: request) else { throw SessionReopenInboxError.conflict }
            return try reopenResult(receipt)
        } catch SessionReopenInboxError.notFound {}
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let nativeSource = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
              nativeSource.matchesNativeSource(caller) else { throw DelegationToolError.invalid("source") }
        // Admission is not authority. The existing consumer renews source and native delegation
        // ownership before the original restore; arbitrary siblings are refused there.
        return try reopenResult(store.submit(request))
    }

    func reopenResult(_ receipt: SessionReopenReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        var result = MCPStdio.text(
            String(bytes: data, encoding: .utf8) ?? "", isError: [.refused, .unknown].contains(receipt.phase),
        )
        result["structuredContent"] = try JSONSerialization.jsonObject(with: data)
        return result
    }
}

enum SessionReopenToolDefinitions {
    static var tools: [[String: Any]] {
        [tool(status: false), tool(status: true)]
    }

    private static func tool(status: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "request_id": ["type": "string", "format": "uuid"],
            "source_session_id": ["type": "string", "format": "uuid"],
            "source_thread_id": ["type": "string", "minLength": 1],
            "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
        ]
        var required = ["request_id", "cwd"]
        if !status {
            properties["session_id"] = ["type": "string", "format": "uuid"]
            properties["account_id"] = ["type": "string", "format": "uuid"]
            properties["thread_id"] = ["type": "string", "minLength": 1]
            properties["original_cwd"] = ["type": "string", "description": "Exact original absolute target CWD"]
            properties["release_session_latch"] = ["type": "boolean", "default": false]
            properties["delegation_id"] = ["type": "string", "description": "Existing direct lead/worker delegation"]
            required += ["session_id", "account_id", "thread_id", "original_cwd"]
        }
        var schema = DelegationToolDefinitions.schema(properties: properties, required: required)
        schema["oneOf"] = [["required": ["source_session_id", "source_thread_id"]], ["required": ["external_agent_id"]]]
        return [
            "name": status ? "cockpit_session_reopen_status" : "cockpit_session_reopen",
            "description": status ? "Reads only this native caller's durable reopen receipt, even after app stop."
                : "Requests original-session reopen. No Goal resume or input, except one note that continues a "
                + "Claude /goal that was open and unpaused when its process ended. Only self or a verified "
                + "direct lead/worker pair with delegation_id may act. No sibling rights. Global/project STOP "
                + "remain; only explicit release_session_latch releases the exact target's session latch. "
                + "queued is admission, not started. Same request_id and binding on retries; unknown never replays. "
                + RuntimeControlToolDefinitions.externalRule,
            "inputSchema": schema,
        ]
    }
}
