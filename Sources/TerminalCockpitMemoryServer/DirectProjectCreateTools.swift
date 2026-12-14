import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension DelegationMCPServer {
    func projectCreate(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        let caller = try projectCreateCaller(arguments)
        if statusOnly {
            return try projectCreateStatus(arguments, caller: caller)
        }
        guard arguments["lead_task"] == nil || arguments["lead_task"] is String else {
            throw DirectProjectCreateError.invalid("lead_task")
        }
        let request = try DirectProjectCreateRequest(
            id: requiredProjectCreateText(arguments, "request_id"), caller: caller,
            userRequestID: caller.isManaged
                ? requiredProjectCreateText(arguments, "user_request_id") : text(arguments["user_request_id"]),
            path: requiredProjectCreateText(arguments, "path"),
            registerExisting: arguments["register_existing"] as? Bool ?? false,
            leadTask: arguments["lead_task"] as? String,
        )
        let store = DirectProjectCreateInbox(inbox: inbox)
        if let existing = try? store.status(id: request.id, caller: caller) {
            guard existing.request == request else { throw DirectProjectCreateError.conflict }
            return try projectCreateReceipt(existing)
        }
        guard try OrchestratorMessageInbox(inbox: inbox).caller(
            accountID: accountID, sessionID: caller.sessionID, threadID: caller.threadID, cwd: caller.cwd,
        ) == caller else { throw DirectProjectCreateError.unavailable }
        if !caller.isManaged {
            // Creating a project is steering: the user's external-control setting must be on.
            _ = try requireExternalAgent(caller, arguments: arguments, steering: true)
        }
        return try projectCreateReceipt(store.submit(request))
    }

    private func projectCreateStatus(
        _ arguments: [String: Any], caller: OrchestratorMessageCaller,
    ) throws -> [String: Any] {
        try projectCreateReceipt(DirectProjectCreateInbox(inbox: inbox).status(
            id: requiredProjectCreateText(arguments, "request_id"), caller: caller,
        ))
    }

    /// A managed tile, or a declared external agent: its receipt stays bound to that agent ID,
    /// its `source_thread_id`, `cwd` and the helper's account, like an external delegation's.
    private func projectCreateCaller(_ arguments: [String: Any]) throws -> OrchestratorMessageCaller {
        if arguments["external_agent_id"] != nil {
            let caller = try storedOrchestratorCaller(arguments)
            guard caller.externalAgentID != nil else { throw DirectProjectCreateError.invalid("external_agent_id") }
            return caller
        }
        guard let sessionID = arguments["source_session_id"] as? String,
              UUID(uuidString: sessionID) != nil else {
            throw DirectProjectCreateError.invalid("source_session_id")
        }
        let caller = try storedOrchestratorCaller(arguments)
        guard caller.isManaged else { throw DirectProjectCreateError.invalid("source_session_id") }
        return caller
    }

    private func requiredProjectCreateText(_ arguments: [String: Any], _ key: String) throws -> String {
        try requiredMessageText(arguments, key)
    }

    private func projectCreateReceipt(_ receipt: DirectProjectCreateReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(receipt)
        let structured = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return [
            "content": [["type": "text", "text": String(data: data, encoding: .utf8) ?? ""]],
            "structuredContent": structured,
            "isError": false,
        ]
    }
}
