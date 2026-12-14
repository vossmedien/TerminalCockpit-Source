import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

/// `cockpit_runtime_switch`, `cockpit_session_goal` and the external-operator branches of stop and
/// reopen. They write the same inbox requests as the helper's CLI commands; the app takes them on
/// the same paths and writes the same receipts. `SessionControlAuthority` decides who may ask, and
/// `admit` names the origin every written request carries.
extension DelegationMCPServer {
    func steeringResult(_ name: String?, arguments: [String: Any]) throws -> [String: Any] {
        let statusOnly = name?.hasSuffix("_status") == true
        switch name {
        case "cockpit_runtime_switch", "cockpit_runtime_switch_status":
            return try runtimeSwitch(arguments, statusOnly: statusOnly)
        case "cockpit_session_goal", "cockpit_session_goal_status":
            return try sessionGoal(arguments, statusOnly: statusOnly)
        case "cockpit_session_answer", "cockpit_session_answer_status":
            return try sessionDialogAnswer(arguments, statusOnly: statusOnly)
        case "cockpit_project_stop_release", "cockpit_project_stop_release_status":
            return try projectStopRelease(arguments, statusOnly: statusOnly)
        case "cockpit_account_reserve", "cockpit_account_reserve_status":
            return try accountReserve(arguments, statusOnly: statusOnly)
        case "cockpit_accounts":
            return try accounts(arguments)
        default:
            return try sessionReopen(arguments, statusOnly: statusOnly)
        }
    }

    func controlAuthority(_ arguments: [String: Any]) throws -> SessionControlAuthority {
        let agent = arguments["external_agent_id"]
        guard agent == nil || agent is String else { throw SessionControlRefusal.invalidAgent }
        return try SessionControlAuthority.resolve(
            externalAgentID: agent as? String, hints: hints(arguments),
            snapshot: SessionInsightStore(inbox: inbox).read(),
            controlToken: arguments["control_token"] as? String,
        )
    }

    /// The one check before a steering request is written (`SessionControlAuthority.admit`). `build`
    /// makes the request for an origin: a draft (never written) gives the binding, and only the
    /// admitted origin is stored. A refusal throws its code and writes nothing.
    func admitted<Request: ControlledRequest>(
        _ arguments: [String: Any], hints explicitHints: SessionInsightHints? = nil,
        build: (ControlOrigin) throws -> Request,
    ) throws -> (request: Request, authority: SessionControlAuthority) {
        let agent = arguments["external_agent_id"]
        guard agent == nil || agent is String else { throw SessionControlRefusal.invalidAgent }
        let binding = try build(.legacy).controlBinding
        let admission = try SessionControlAuthority.admit(
            binding, externalAgentID: agent as? String, hints: explicitHints ?? hints(arguments),
            snapshot: SessionInsightStore(inbox: inbox).read(), controlToken: arguments["control_token"] as? String,
        )
        let request = try build(admission.origin)
        guard request.controlBinding == binding else { throw DelegationToolError.invalid("request") }
        return (request, admission.authority)
    }

    func runtimeSwitch(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        let authority = try controlAuthority(arguments)
        let id = try controlRequestID(arguments)
        try requireOwnRequest(id, authority: authority, reading: statusOnly)
        if statusOnly || inbox.runtimeSwitchResult(for: id) != nil {
            return try runtimeControlResult(id, waiting: inbox.isWaiting(id), includesSwitchOutcome: true)
        }
        let admission = try admitted(arguments) { try Self.runtimeSwitchRequest(arguments, origin: $0).get() }
        var request = admission.request
        // Switching a worker's runtime is its lead's right, like stopping it; the app checks the link.
        request.caller = try admission.authority.workerSwitchCaller(
            target: request.session, sessions: SessionInsightStore(inbox: inbox).read()?.sessions ?? [],
        )
        // An unknown account gets the same ground as cockpit_delegate (TC#28), before anything is queued.
        _ = try unrefusedAccount(request.account, provider: nil)
        try inbox.submit(request)
        return try runtimeControlResult(request.id, waiting: inbox.isWaiting(request.id), includesSwitchOutcome: true)
    }

    func sessionGoal(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        let authority = try controlAuthority(arguments)
        let id = try controlRequestID(arguments)
        try requireOwnRequest(id, authority: authority, reading: statusOnly)
        if statusOnly || inbox.runtimeSwitchResult(for: id) != nil {
            return try runtimeControlResult(id, waiting: inbox.isGoalWaiting(id))
        }
        let goalArguments = Self.ownTileByDefault(arguments, authority: authority)
        let admission = try admitted(arguments) { try Self.sessionGoalRequest(goalArguments, origin: $0).get() }
        var request = admission.request
        if request.clear == true, case let .managedSelf(caller) = admission.authority {
            // Ending a worker's goal is its lead's right, like stopping it; the app checks the link. A tile
            // ending its own names itself too: no caller is the operator, whose end interrupts the turn
            // (327E3832, 31.10.2026: Escape one second after its report, goal end refused).
            request.caller = caller
        } else if !admission.authority.allows(target: request.session) {
            throw SessionControlRefusal.foreignTarget
        }
        try inbox.submit(request)
        return try runtimeControlResult(request.id, waiting: inbox.isGoalWaiting(request.id))
    }

    /// A tile steering itself need not know its own ID (AE8B5C, 26.10.2026: a worker could not end its
    /// goal for lack of it): without `session` the helper's bound tile is meant.
    static func ownTileByDefault(_ arguments: [String: Any], authority: SessionControlAuthority) -> [String: Any] {
        guard arguments["session"] == nil, case let .managedSelf(own) = authority else { return arguments }
        var arguments = arguments
        arguments["session"] = own
        return arguments
    }

    /// A stored receipt answers only whoever wrote its request: agents make up request IDs and they
    /// collide (26DDCC63, 06.12.2026: a worker's own goal end returned another project's tile and receipt,
    /// docs/qa/session-goal-foreign-tile). A tile owns its `managed` requests, the coordinator's helper
    /// (`authority` nil) `app` ones, an external agent its own; the operator may read every receipt,
    /// as it may steer every tile. A receipt without its request names no owner. Nothing foreign is read.
    func requireOwnRequest(_ id: String, authority: SessionControlAuthority?, reading: Bool) throws {
        let operatorReads = if reading, case .externalOperator? = authority {
            true
        } else {
            false
        }
        guard let stored = inbox.runtimeControlRequester(id) else {
            guard operatorReads || inbox.runtimeSwitchResult(for: id) == nil else { throw RequestIDForeign() }
            return
        }
        let owns = switch authority {
        case let .managedSelf(own)?: stored.origin == .managed(sessionID: own)
        case nil: stored.origin == .app
        case let .externalOperator(agent)?: operatorReads || stored.externalAgent == agent
        }
        guard owns else { throw RequestIDForeign() }
    }

    /// The request builders store a UUID in lowercase; every lookup uses that same form, so an
    /// uppercase ID finds its receipt for status and for a retry of a completed request.
    func controlRequestID(_ arguments: [String: Any]) throws -> String {
        let id = try requiredMessageText(arguments, "request_id")
        return UUID(uuidString: id).map { $0.uuidString.lowercased() } ?? id
    }

    /// The CLI's own request builder, so both entry points validate alike.
    static func runtimeSwitchRequest(_ arguments: [String: Any], origin: ControlOrigin)
        -> Result<RuntimeSwitchRequest, RuntimeSwitchCommand.InvalidOptions> {
        var options = stringOptions(arguments, ["session", "provider", "account", "model", "reasoning"])
        options["request-id"] = arguments["request_id"] as? String
        if let fast = arguments["fast"] {
            guard let enabled = fast as? Bool else { return .failure(.init("fast erwartet true oder false")) }
            options["fast"] = enabled ? "on" : "off"
        }
        if let pause = arguments["pause"] {
            guard let enabled = pause as? Bool else { return .failure(.init("pause erwartet true oder false")) }
            options["pause"] = enabled ? "on" : "off"
        }
        if let release = arguments["release_session_latch"] {
            guard let enabled = release as? Bool else {
                return .failure(.init("release_session_latch erwartet true oder false"))
            }
            options["release-session-latch"] = enabled ? "on" : "off"
        }
        if let cancel = arguments["cancel"] {
            guard let enabled = cancel as? Bool else { return .failure(.init("cancel erwartet true oder false")) }
            options["cancel"] = enabled ? "on" : "off"
        }
        return RuntimeSwitchCommand.makeRequest(options, origin: origin)
    }

    static func sessionGoalRequest(_ arguments: [String: Any], origin: ControlOrigin)
        -> Result<SessionGoalRequest, RuntimeSwitchCommand.InvalidOptions> {
        var options = stringOptions(arguments, ["session", "goal"])
        options["request-id"] = arguments["request_id"] as? String
        if let discard = arguments["discard_draft"] {
            guard let enabled = discard as? Bool else {
                return .failure(.init("discard_draft erwartet true oder false"))
            }
            options["discard-draft"] = enabled ? "ja" : nil
        }
        if let clear = arguments["clear"] {
            guard let enabled = clear as? Bool else { return .failure(.init("clear erwartet true oder false")) }
            if enabled {
                options["clear"] = (arguments["reason"] as? String) ?? ""
            }
        }
        return SessionGoalCommand.makeRequest(options, origin: origin)
    }

    /// An external operator's stop takes the CLI's operator path: no caller binding in the request.
    func externalSessionStop(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        guard case .externalOperator = try controlAuthority(arguments)
        else { throw SessionControlRefusal.managedCaller }
        let store = SessionStopInbox(inbox: inbox)
        let id = try requiredMessageText(arguments, "request_id")
        if statusOnly {
            let receipt = try store.status(id: id)
            guard receipt.request.caller == nil else { throw DelegationToolError.invalid("source") }
            return try stopResult(receipt)
        }
        let thread = try requiredMessageText(arguments, "thread_id")
        let (request, granted) = try admitted(arguments) { origin in
            try SessionStopRequest(
                id: id, sessionID: requiredMessageText(arguments, "session_id"),
                accountID: requiredMessageText(arguments, "account_id"),
                expectedThreadID: thread == "none" ? nil : thread,
                closesTile: arguments["close_tile"] as? Bool ?? false, origin: origin,
            )
        }
        guard case .externalOperator = granted else { throw SessionControlRefusal.managedCaller }
        return try stopResult(store.submit(request))
    }

    /// An external operator's reopen takes the CLI's operator path, never resuming a Goal.
    func externalSessionReopen(_ arguments: [String: Any], statusOnly: Bool) throws -> [String: Any] {
        guard case .externalOperator = try controlAuthority(arguments)
        else { throw SessionControlRefusal.managedCaller }
        let store = SessionReopenInbox(inbox: inbox)
        let id = try requiredMessageText(arguments, "request_id")
        if statusOnly {
            let receipt = try store.status(id: id)
            guard receipt.request.caller == nil else { throw SessionReopenInboxError.notFound }
            return try reopenResult(receipt)
        }
        if let release = arguments["release_session_latch"], !(release is Bool) {
            throw DelegationToolError.invalid("release_session_latch")
        }
        let (request, granted) = try admitted(arguments) { origin in
            try SessionReopenRequest(
                id: id, sessionID: requiredMessageText(arguments, "session_id"),
                accountID: requiredMessageText(arguments, "account_id"),
                expectedThreadID: requiredMessageText(arguments, "thread_id", trim: false),
                expectedWorkingDirectory: requiredMessageText(arguments, "original_cwd", trim: false),
                releaseSessionLatch: arguments["release_session_latch"] as? Bool ?? false, origin: origin,
            )
        }
        guard case .externalOperator = granted else { throw SessionControlRefusal.managedCaller }
        return try reopenResult(store.submit(request))
    }

    static func stringOptions(_ arguments: [String: Any], _ keys: [String]) -> [String: String] {
        keys.reduce(into: [:]) { options, key in
            if let value = arguments[key] as? String, !value.isEmpty {
                options[key] = value
            }
        }
    }

    /// queued while the app has not taken it; running while it executes; done/unknown with the app's own
    /// result lines (unknown only when the claiming app ended without a result); failed
    /// with `reason` (and the open `dialog`) when the tile held the input and nothing was entered.
    func runtimeControlResult(
        _ id: String, waiting: Bool, includesSwitchOutcome: Bool = false,
    ) throws -> [String: Any] {
        let result = inbox.runtimeSwitchResult(for: id)
        guard result != nil || waiting else { throw DelegationToolError.invalid("request_id") }
        let phase = result.map { Self.phaseName($0.phase) } ?? "queued"
        var structured: [String: Any] = ["request_id": id, "phase": phase]
        if let result {
            structured["applied"] = result.applied
            structured["total"] = result.total
            structured["lines"] = result.lines
            structured["reason"] = result.reason
            if includesSwitchOutcome, result.phase != .running, result.phase != .unknown {
                let summary = RuntimeSwitchCommand.outcomeSummary(for: result)
                structured["effective"] = summary.effective
                structured["outcome"] = summary.label
                if structured["reason"] == nil {
                    structured["reason"] = summary.reason
                }
            }
            structured["dialog"] = result.dialog.map { dialog in
                var shown: [String: Any] = ["prompt": dialog.prompt ?? "", "options": dialog.options]
                shown["id"] = dialog.id
                return shown
            }
        }
        let data = try JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys])
        let failed = ["unknown", "failed"].contains(phase)
        var reply = MCPStdio.text(String(bytes: data, encoding: .utf8) ?? "", isError: failed)
        reply["structuredContent"] = structured
        return reply
    }

    static func phaseName(_ phase: RuntimeSwitchResultPhase?) -> String {
        switch phase {
        case .unknown: "unknown"
        case .running: "running"
        case .blocked: "failed"
        case nil: "done"
        }
    }
}

/// `requireOwnRequest`: the ID is another caller's; its receipt stays unread and nothing is written.
struct RequestIDForeign: LocalizedError {
    var errorDescription: String? {
        "REQUEST_ID_FOREIGN: Diese request_id gehört zur Anfrage eines anderen Aufrufers; nichts gelesen, "
            + "nichts geschrieben. Bitte für jede neue Absicht eine neue, echte UUID verwenden (z. B. uuidgen)."
    }
}
