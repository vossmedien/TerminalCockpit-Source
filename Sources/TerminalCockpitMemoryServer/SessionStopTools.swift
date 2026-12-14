import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func sessionStop(_ arguments: [String: Any]) throws -> [String: Any] {
        if arguments["external_agent_id"] != nil {
            return try externalSessionStop(arguments, statusOnly: false)
        }
        // A stop names its target, even the caller's own: a call without one stopped the caller
        // (TC#110, 18.11.2026). Nothing is resolved or stored before the target is known.
        guard let target = arguments["session_id"] as? String, !target.isEmpty else {
            throw SessionStopTargetRequired()
        }
        let hints = try stopCaller(arguments)
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let caller = SessionInsightCaller.resolve(hints, in: snapshot.sessions), caller.mayControl,
              caller.entry.accountID?.lowercased() == hints.accountID?.lowercased(),
              let sourceThread = caller.entry.nativeThreadID
        else { throw DelegationToolError.invalid("source") }
        let bound = SessionInsightHints(
            sessionID: caller.entry.id, processAncestors: hints.processAncestors, accountID: hints.accountID,
            workingDirectory: caller.entry.workingDirectory,
        )
        // Its own explicit session_id lets the bound tile stop itself without knowing its other IDs;
        // any it names must still match its binding, which the Cockpit checks again before effects.
        let own = target.lowercased() == caller.entry.id.lowercased()
        let requestID = try stopString(arguments, "request_id")
        let stored = storedStopRequest(id: requestID, target: target)
        let expectedThread = try resolveStopExpectedThread(
            arguments, target: target, own: own, sourceThread: sourceThread, stored: stored,
            sessions: snapshot.sessions,
        )
        let account = try arguments["account_id"] == nil
            ? Self.stopTargetAccount(
                target, known: own ? caller.entry.accountID : stored?.accountID, in: snapshot.sessions,
            )
            : stopString(arguments, "account_id")
        let request = try admitted(arguments, hints: hints) { origin in
            try SessionStopRequest(
                id: requestID, sessionID: target, accountID: account, expectedThreadID: expectedThread,
                caller: bound, sourceThreadID: sourceThread, closesTile: arguments["close_tile"] as? Bool ?? false,
                origin: origin,
            )
        }.request
        return try stopResult(SessionStopInbox(inbox: inbox).submit(request))
    }

    private func storedStopRequest(id requestID: String, target: String) -> SessionStopRequest? {
        (try? SessionStopInbox(inbox: inbox).status(id: requestID).request).flatMap {
            $0.sessionID == target.lowercased() ? $0 : nil
        }
    }

    private func resolveStopExpectedThread(
        _ arguments: [String: Any], target: String, own: Bool, sourceThread: String,
        stored: SessionStopRequest?, sessions: [SessionInsightEntry],
    ) throws -> String? {
        if arguments["thread_id"] != nil {
            let value = try stopString(arguments, "thread_id")
            return value == "none" ? nil : value
        }
        return own ? sourceThread : try Self.stopTargetThread(target, stored: stored, in: sessions)
    }

    func sessionStopStatus(_ arguments: [String: Any]) throws -> [String: Any] {
        if arguments["external_agent_id"] != nil {
            return try externalSessionStop(arguments, statusOnly: true)
        }
        let receipt = try SessionStopInbox(inbox: inbox).status(id: stopString(arguments, "request_id"))
        let hints = try stopCaller(arguments)
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let caller = SessionInsightCaller.resolve(hints, in: snapshot.sessions), caller.mayControl,
              let owner = receipt.request.caller, caller.entry.id == owner.sessionID,
              caller.entry.nativeThreadID == receipt.request.sourceThreadID,
              owner.accountID == hints.accountID,
              owner.workingDirectory == hints.workingDirectory,
              hints.sessionID == nil || hints.sessionID == owner.sessionID else {
            throw DelegationToolError.invalid("source")
        }
        return try stopResult(receipt)
    }

    private func stopCaller(_ arguments: [String: Any]) throws -> SessionInsightHints {
        let cwd = try stopString(arguments, "cwd")
        guard cwd.hasPrefix("/"), let accountID else { throw DelegationToolError.invalid("source") }
        return .init(
            sessionID: sessionID, processAncestors: ProcessAncestry.ancestors(), accountID: accountID,
            workingDirectory: cwd,
        )
    }

    /// The target's native thread from the snapshot when `thread_id` was omitted (TC#334): nil for
    /// threadless providers like Antigravity, or the stored binding on a retry once the tile left the
    /// snapshot. Missing or ambiguous targets still fail naming `thread_id`.
    static func stopTargetThread(
        _ target: String, stored: SessionStopRequest?, in sessions: [SessionInsightEntry],
    ) throws -> String? {
        if let stored {
            return stored.expectedThreadID
        }
        let matches = sessions.filter { $0.id.lowercased() == target.lowercased() }
        guard matches.count == 1, let entry = matches.first else {
            throw DelegationToolError.missing("thread_id")
        }
        return entry.nativeThreadID.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The account of the one tile `target` names in the snapshot; none or several distinct ones refuse
    /// with a message naming the field, never a guess.
    static func stopTargetAccount(
        _ target: String, known: String?, in sessions: [SessionInsightEntry],
    ) throws -> String {
        if let known, !known.isEmpty {
            return known
        }
        let accounts = Set(sessions.filter { $0.id.lowercased() == target.lowercased() }
            .compactMap { $0.accountID?.lowercased() }.filter { !$0.isEmpty })
        guard accounts.count == 1, let account = accounts.first else {
            throw SessionStopAccountUnresolved(ambiguous: accounts.count > 1)
        }
        return account
    }

    private func stopString(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = arguments[key] as? String, !value.isEmpty else { throw DelegationToolError.missing(key) }
        return value
    }

    func stopResult(_ receipt: SessionStopReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        var result = MCPStdio.text(
            String(bytes: data, encoding: .utf8) ?? "", isError: receipt.phase == .failed || receipt.phase == .unknown,
        )
        result["structuredContent"] = try JSONSerialization.jsonObject(with: data)
        return result
    }
}

/// `cockpit_session_stop` without `session_id`: refused before anything is resolved or stored.
struct SessionStopTargetRequired: LocalizedError, Equatable {
    var errorDescription: String? {
        "TARGET_REQUIRED: cockpit_session_stop braucht session_id; ohne ausdrückliches Ziel wird nichts "
            + "gestoppt. Eigener Worker: session_id, account_id und thread_id aus cockpit_sessions. "
            + "Sich selbst stoppen nur mit der eigenen session_id."
    }
}

/// `cockpit_session_stop` without `account_id` whose target has no single account in the snapshot.
struct SessionStopAccountUnresolved: LocalizedError, Equatable {
    let ambiguous: Bool

    var errorDescription: String? {
        let cause = ambiguous ? "ist mehrdeutig" : "ist im aktuellen Sessionstand nicht bekannt"
        return "ACCOUNT_UNRESOLVED: Das Konto der Zielsession \(cause); nichts gestoppt. "
            + "account_id aus cockpit_sessions (structured) angeben."
    }
}

enum SessionStopToolDefinitions {
    static var tools: [[String: Any]] {
        [tool(status: false), tool(status: true)]
    }

    private static func tool(status: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            "request_id": ["type": "string", "format": "uuid"],
            "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
        ]
        let required = status ? ["request_id", "cwd"] : ["request_id", "cwd", "session_id"]
        if !status {
            properties["session_id"] = [
                "type": "string", "format": "uuid", "description": "Required target; your own ID stops yourself",
            ]
            properties["account_id"] = ["type": "string", "format": "uuid", "description": "Optional: target's own"]
            properties["thread_id"] = [
                "type": "string",
                "description": "Optional: target's native thread ID (cockpit_sessions) or none; "
                    + "omitted uses its snapshot thread",
            ]
            properties["close_tile"] = [
                "type": "boolean", "default": false,
                "description": "Also close the tile (external operator; own or, as project lead, project worker "
                    + "that reported or is stopped). Else CLOSE_REFUSED, nothing stopped: stop first "
                    + "(new request_id), then close.",
            ]
        }
        return [
            "name": status ? "cockpit_session_stop_status" : "cockpit_session_stop",
            "description": status ? "Reads this caller's durable stop receipt."
                : "Stops the named session_id (own or owned linked worker), keeping tile/history/Goal. "
                + "No session_id: TARGET_REQUIRED. "
                + "Stopping an unreported own worker ends its delegation (abort report, "
                + "claims freed, branch kept). "
                + "Same request_id on retries. queued = accepted only; await stopped or failed before "
                + "reporting. stopped = ended, restart-locked. Never replay unknown. Needs running Cockpit. "
                + RuntimeControlToolDefinitions.externalRule,
            "inputSchema": [
                "type": "object", "properties": properties, "required": required, "additionalProperties": false,
            ],
        ]
    }
}
