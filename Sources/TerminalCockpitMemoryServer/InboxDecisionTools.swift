import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

/// `cockpit_inbox_decisions`, `cockpit_inbox_action` and its status: an authorized observer reads the
/// open decisions of the Mac inbox, answers or archives them. `SessionControlAuthority` decides who
/// may: an external agent only while the user allows external control, a tile for its own entries and a
/// project's lead for its workers' questions (`inboxAllows`, TC#76; the app decides again before the effect).
extension DelegationMCPServer {
    func inboxDecisionResult(_ name: String?, arguments: [String: Any]) throws -> [String: Any] {
        let authority = try controlAuthority(arguments)
        let desk = InboxDecisionDesk(inbox: inbox)
        switch name {
        case "cockpit_inbox_decisions":
            guard let snapshot = desk.snapshot() else { throw cockpitControlRefusalForMissingDesk() }
            let sessions = SessionInsightStore(inbox: inbox).read()?.sessions ?? []
            let entries = snapshot.entries.filter { authority.inboxLists($0, sessions: sessions) }
            return try structured(InboxDecisionSnapshot(writtenAt: snapshot.writtenAt, entries: entries))
        case "cockpit_inbox_action_status":
            let receipt = try desk.status(id: requiredMessageText(arguments, "request_id"))
            guard receipt.request.caller == Self.inboxCaller(authority) else { throw InboxDecisionDeskError.notFound }
            return try structured(receipt, isError: [.failed, .unknown].contains(receipt.phase))
        default:
            if arguments["answers"] != nil {
                return try inboxBatchAnswerResult(arguments, authority: authority, desk: desk)
            }
            // A retry by number finds its receipt first: the entry it acted on may have closed since (TC#226).
            if let receipt = try Self.shortIDRetry(arguments, caller: Self.inboxCaller(authority), desk: desk) {
                return try structured(receipt)
            }
            let request = try inboxActionRequest(arguments, authority: authority, desk: desk)
            if let entry = desk.snapshot()?.entries.first(where: { $0.eventID == request.eventID }),
               !authority.inboxAllows(entry, sessions: SessionInsightStore(inbox: inbox).read()?.sessions ?? []) {
                throw SessionControlRefusal.foreignTarget
            }
            return try structured(desk.submit(request))
        }
    }

    /// Batch answers (`Q33 ja, Q35 A, Q39 2`; TC#233): each line becomes its own `InboxActionRequest` under the
    /// same caller permissions (`inboxAllows`); rejected lines report their reason without blocking the rest.
    private func inboxBatchAnswerResult(
        _ arguments: [String: Any], authority: SessionControlAuthority, desk: InboxDecisionDesk,
    ) throws -> [String: Any] {
        guard let answers = arguments["answers"] as? String,
              arguments["action"] as? String == InboxActionRequest.Action.answer.rawValue
        else { throw InboxDecisionDeskError.invalid }
        for conflict in ["event_id", "short_id", "event_revision", "text"] where arguments[conflict] != nil {
            throw DelegationToolError.invalid(conflict)
        }
        let id = try requiredMessageText(arguments, "request_id")
        let sessions = SessionInsightStore(inbox: inbox).read()?.sessions ?? []
        guard let result = try desk.submitBatch(
            requestID: id, answers: answers, caller: Self.inboxCaller(authority),
            allows: { authority.inboxAllows($0, sessions: sessions) },
        ) else { throw cockpitControlRefusalForMissingDesk() }
        return try structured(result, isError: result.acceptedCount == 0)
    }

    /// By `event_id` with the `event_revision` the caller saw, or by `short_id` (TC#226): the number names one
    /// entry for good, so it resolves to that entry's event ID and listed revision; a closed or unknown number is
    /// refused, never sent to another entry.
    private func inboxActionRequest(
        _ arguments: [String: Any], authority: SessionControlAuthority, desk: InboxDecisionDesk,
    ) throws -> InboxActionRequest {
        guard let action = (arguments["action"] as? String).flatMap(InboxActionRequest.Action.init(rawValue:))
        else { throw InboxDecisionDeskError.invalid }
        let id = try requiredMessageText(arguments, "request_id")
        let caller = Self.inboxCaller(authority)
        guard let shortID = arguments["short_id"] as? String else {
            guard let revision = arguments["event_revision"] as? Int else { throw InboxDecisionDeskError.invalid }
            return try InboxActionRequest(
                id: id, eventID: requiredMessageText(arguments, "event_id"), action: action,
                text: arguments["text"] as? String, eventRevision: revision, caller: caller,
            )
        }
        guard arguments["event_id"] == nil else { throw DelegationToolError.invalid("event_id") }
        let entry = try Self.shortIDEntry(shortID, desk: desk)
        // An answer holds for its question at any revision (the app's answer way); anything else names the one seen.
        let seen = arguments["event_revision"] as? Int
        guard seen.map({ $0 == entry.eventRevision }) ?? (action == .answer)
        else { throw InboxDecisionDeskError.invalid }
        return try InboxActionRequest(
            id: id, eventID: entry.eventID, action: action, text: arguments["text"] as? String,
            eventRevision: entry.eventRevision, caller: caller, shortID: entry.shortID,
        )
    }

    /// This caller's receipt for the same request by the same number, action and text; the same request ID
    /// with another intent is a conflict, as on the `event_id` way.
    static func shortIDRetry(
        _ arguments: [String: Any], caller: String, desk: InboxDecisionDesk,
    ) throws -> InboxActionReceipt? {
        guard let typed = arguments["short_id"] as? String, let id = arguments["request_id"] as? String,
              let receipt = try? desk.status(id: id), receipt.request.caller == caller else { return nil }
        let request = receipt.request
        guard request.shortID == InboxShortNumbers.number(typed).map(InboxShortNumbers.label),
              request.action.rawValue == arguments["action"] as? String,
              request.text == (request.action == .answer ? arguments["text"] as? String : nil),
              (arguments["event_revision"] as? Int).map({ $0 == request.eventRevision }) ?? true
        else { throw InboxDecisionDeskError.conflict }
        return receipt
    }

    /// The open entry a `Q<n>` names in the published list; the caller's rights are checked after, as for an
    /// event ID.
    static func shortIDEntry(_ shortID: String, desk: InboxDecisionDesk) throws -> InboxDecisionEntry {
        guard let resolution = desk.resolve(shortID: shortID) else {
            throw SessionInsightStore(inbox: DelegationInbox(directory: desk.directory)).read().flatMap {
                if case let .aging(age) = $0.freshness() {
                    return SessionControlRefusal.cockpitUnresponsive(pid: $0.appProcess, age: age)
                }
                return nil
            } ?? SessionControlRefusal.cockpitNotRunning
        }
        guard case let .open(entry) = resolution else {
            throw InboxShortIDRefusal(InboxShortNumbers.refusal(shortID, resolution) ?? "")
        }
        return entry
    }

    static func inboxCaller(_ authority: SessionControlAuthority) -> String {
        switch authority {
        case let .externalOperator(agent): "external:" + agent
        case let .managedSelf(session): "session:" + session
        }
    }

    private func structured(_ value: some Encodable, isError: Bool = false) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        var result = MCPStdio.text(String(bytes: data, encoding: .utf8) ?? "", isError: isError)
        result["structuredContent"] = try JSONSerialization.jsonObject(with: data)
        return result
    }
}

enum InboxDecisionToolDefinitions {
    static let names: Set = ["cockpit_inbox_decisions", "cockpit_inbox_action", "cockpit_inbox_action_status"]

    static var tools: [[String: Any]] {
        [list, action, status]
    }

    private static var caller: [String: Any] {
        [
            "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
        ]
    }

    private static var list: [String: Any] {
        tool(
            "cockpit_inbox_decisions",
            "Lists open inbox decisions (questions, pending, failures; settled archived). Choices list options. "
                + "owed:true: no session waits. "
                + RuntimeControlToolDefinitions.externalRule,
            properties: caller, required: ["cwd"],
        )
    }

    private static var action: [String: Any] {
        var properties = caller
        properties["request_id"] = ["type": "string", "format": "uuid", "description": "UUID; same on retry"]
        properties["event_id"] = ["type": "string", "minLength": 1]
        properties["short_id"] = ["type": "string", "description": "Q<n> instead of event_id"]
        properties["event_revision"] = ["type": "integer", "minimum": 0, "description": "List revision"]
        properties["action"] = ["type": "string", "enum": ["archive", "answer"]]
        properties["text"] = ["type": "string", "description": "Answer text"]
        properties["answers"] = ["type": "string", "description": "Batch: Q1 ja, Q2 A"]
        return tool(
            "cockpit_inbox_action",
            "Archives or answers an inbox entry (or batch via answers); stale revision refused. "
                + "queued = accepted; status: cockpit_inbox_action_status. "
                + RuntimeControlToolDefinitions.externalRule,
            properties: properties, required: ["cwd", "request_id", "action"],
        )
    }

    private static var status: [String: Any] {
        var properties = caller
        properties["request_id"] = ["type": "string", "format": "uuid"]
        return tool(
            "cockpit_inbox_action_status",
            "Reads this caller's inbox action receipt: queued, done, failed or unknown (begun, never repeated).",
            properties: properties, required: ["cwd", "request_id"],
        )
    }

    private static func tool(
        _ name: String, _ description: String, properties: [String: Any], required: [String],
    ) -> [String: Any] {
        [
            "name": name, "description": description,
            "inputSchema": [
                "type": "object", "properties": properties, "required": required, "additionalProperties": false,
            ],
        ]
    }
}
