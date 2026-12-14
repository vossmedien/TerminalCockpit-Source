import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

/// `cockpit_session_answer` answers a selection open in a tile; `cockpit_project_stop_release` lifts a
/// project's stop gate. Both write durable inbox requests the app takes on its own paths and answer
/// with the same receipt format as `cockpit_session_goal`.
extension DelegationMCPServer {
    /// A tile answers its own dialogs; its project's lead, the orchestrator and an allowed external agent
    /// also another tile's permission dialog, which the app decides (docs/qa/permission-dialog-answer.md).
    func sessionDialogAnswer(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        let coordinator = coordinatorSourceID != nil && arguments["external_agent_id"] == nil
        let origin: ControlOrigin? = try coordinator ? coordinatorOrigin(arguments) : nil
        let authority: SessionControlAuthority? = try coordinator ? nil : controlAuthority(arguments)
        let id = try controlRequestID(arguments)
        try requireOwnRequest(id, authority: authority, reading: statusOnly)
        if statusOnly || inbox.runtimeSwitchResult(for: id) != nil {
            return try runtimeControlResult(id, waiting: inbox.isDialogAnswerWaiting(id))
        }
        let session = try dialogAnswerSession(arguments)
        guard let tile = UUID(uuidString: session) else { throw DelegationToolError.invalid("session") }
        let options = arguments["options"] as? [Int]
        guard arguments["options"] == nil || options.map(SessionDialogAnswerRequest.validList) == true,
              options == nil || arguments["option"] == nil else { throw DelegationToolError.invalid("options") }
        guard let option = options?.first ?? arguments["option"] as? Int, option > 0
        else { throw DelegationToolError.invalid("option") }
        let target = tile.uuidString.lowercased()
        try authority?.dialogAnswerAllows(
            target: target, sessions: SessionInsightStore(inbox: inbox).read()?.sessions ?? [],
        )
        let dialog = arguments["dialog"] as? String
        guard dialog.map({ !$0.isEmpty && $0.utf8.count <= 200 }) ?? true
        else { throw DelegationToolError.invalid("dialog") }
        let build = { (origin: ControlOrigin) in
            SessionDialogAnswerRequest(
                id: id, session: target, option: option, dialog: dialog, options: options, origin: origin,
            )
        }
        let request = try origin.map(build) ?? admitted(arguments, build: build).request
        try inbox.submit(request)
        Self.awaitDialogAnswer(request.id, inbox: inbox)
        return try runtimeControlResult(request.id, waiting: inbox.isDialogAnswerWaiting(request.id))
    }

    /// The tile by `session`, or by the `short_id` (TC#226) of its listed question or tile dialog: that entry's
    /// session, never another; both given must name the same tile. Like `session` it answers the dialog open
    /// there now; `dialog` pins it. A board ticket, failure or lead decision has no tile dialog to answer, and an
    /// owed question's session went on: both refused. Rights are checked after.
    private func dialogAnswerSession(_ arguments: [String: Any]) throws -> String {
        guard let shortID = arguments["short_id"] as? String else {
            return try requiredMessageText(arguments, "session")
        }
        let entry = try Self.shortIDEntry(shortID, desk: InboxDecisionDesk(inbox: inbox))
        guard ["question", "permission"].contains(entry.kind), entry.status == "waiting", entry.owed != true,
              let session = entry.sessionID,
              (arguments["session"] as? String).map({ $0.lowercased() == session }) ?? true
        else { throw DelegationToolError.invalid("short_id") }
        return session
    }

    /// The app takes control requests every 5 s (`CockpitQuestionLoop.interval`); tests shorten both.
    nonisolated(unsafe) static var dialogAnswerWait: TimeInterval = 30
    nonisolated(unsafe) static var dialogAnswerClaimWait: TimeInterval = 12

    /// Waits for the app's outcome, so a refusal comes back in this call: `queued`, then DIALOG_ID_REQUIRED only
    /// in the status, left an answer unseen for an hour (TC#207). Still unclaimed after the claim wait (a tile
    /// recognizing its dialog again, TC#40) or running at the end, the call returns what it reads then.
    static func awaitDialogAnswer(_ id: String, inbox: DelegationInbox) {
        let start = Date()
        while Date().timeIntervalSince(start) < dialogAnswerWait {
            if let result = inbox.runtimeSwitchResult(for: id) {
                guard result.phase == .running else { return }
            } else if Date().timeIntervalSince(start) >= dialogAnswerClaimWait {
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// The orchestrator answers as the app (`origin: app`) only from its own verified helper.
    private func coordinatorOrigin(_ arguments: [String: Any]) throws -> ControlOrigin {
        guard arguments["source_session_id"] == nil else { throw DelegationToolError.invalid("source_session_id") }
        return try SessionControlAuthority.admitCoordinator(
            sourceID: coordinatorSourceID, accountID: accountID, workingDirectory: arguments["cwd"] as? String,
            snapshot: SessionInsightStore(inbox: inbox).read(),
        )
    }

    /// Only an external agent the user allowed to steer sessions; a tile in a stopped project is
    /// itself stopped and never lifts its own gate.
    func projectStopRelease(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        guard case let .externalOperator(agent) = try controlAuthority(arguments) else {
            throw SessionControlRefusal.managedCaller
        }
        let id = try controlRequestID(arguments)
        try requireOwnRequest(id, authority: .externalOperator(agentID: agent), reading: statusOnly)
        if statusOnly || inbox.runtimeSwitchResult(for: id) != nil {
            return try runtimeControlResult(id, waiting: inbox.isProjectStopReleaseWaiting(id))
        }
        let project = try requiredMessageText(arguments, "project")
        guard UUID(uuidString: project) != nil || (project.hasPrefix("/") && project.utf8.count <= 4096)
        else { throw DelegationToolError.invalid("project") }
        let request = ProjectStopReleaseRequest(id: id, project: project, agent: agent)
        try inbox.submit(request)
        return try runtimeControlResult(request.id, waiting: inbox.isProjectStopReleaseWaiting(request.id))
    }
}

enum SessionDialogToolDefinitions {
    static var tools: [[String: Any]] {
        [answer(status: false), answer(status: true), release(status: false), release(status: true)]
    }

    private static func base() -> [String: Any] {
        [
            "request_id": ["type": "string", "format": "uuid", "description": "New UUID; unchanged on retries"],
            "cwd": ["type": "string", "description": "Exact absolute caller working directory"],
            "external_agent_id": RuntimeControlToolDefinitions.externalAgentProperty,
        ]
    }

    private static func answer(status: Bool) -> [String: Any] {
        var properties = base()
        let required = ["request_id", "cwd"]
        if !status {
            properties["session"] = ["type": "string", "format": "uuid", "description": "Full tile ID"]
            properties["short_id"] = ["type": "string", "description": "Q<n> instead of session"]
            properties["option"] = [
                "type": "integer", "minimum": 1,
                "description": "Option number as the open dialog shows it",
            ]
            properties["options"] = [
                "type": "array", "items": ["type": "integer"], "minItems": 2, "maxItems": 10,
                "description": "Instead of option: one per open question, in order; all or none",
            ]
            properties["dialog"] = [
                "type": "string", "minLength": 1, "maxLength": 200,
                "description": "Exact receipt dialog.id: only that dialog is answered, else none and the "
                    + "receipt returns the open one. Omitted: only the tile's one dialog open "
                    + "before the call",
            ]
        }
        return [
            "name": status ? "cockpit_session_answer_status" : "cockpit_session_answer",
            "description": status
                ? "Reads a dialog answer receipt: queued, done (applied/total, lines), failed (reason) or unknown."
                : "Chooses an option of a tile's open selection (AskUserQuestion, choice list) as the "
                + "iPhone does. Another tile's Claude permission dialog (dialog.id perm-…): only its "
                + "project's lead, the orchestrator or an allowed external agent, with its `dialog` id, logged; "
                + "else PERMISSION_ANSWER_FORBIDDEN. Waits up to 30 s; a refusal returns here. "
                + RuntimeControlToolDefinitions.externalRule,
            "inputSchema": DelegationToolDefinitions.schema(properties: properties, required: required),
        ]
    }

    private static func release(status: Bool) -> [String: Any] {
        var properties = base()
        var required = ["request_id", "cwd", "external_agent_id"]
        if !status {
            properties["project"] = [
                "type": "string", "minLength": 1, "description": "Project ID or its absolute folder",
            ]
            required.append("project")
        }
        return [
            "name": status ? "cockpit_project_stop_release_status" : "cockpit_project_stop_release",
            "description": status
                ? "Reads a project stop release receipt: queued, done (applied/total, lines) or unknown."
                : "Lifts a project's stop gate like the project's Fortsetzen in the Cockpit: new delegations may "
                + "start again, stopped tiles stay stopped and nothing starts by itself. Only an external agent "
                + "while the user allows \"Externe Agenten dürfen Sessions steuern\"; the app checks it again "
                + "and records the release in the coordinator chat and log.",
            "inputSchema": DelegationToolDefinitions.schema(properties: properties, required: required),
        ]
    }
}
