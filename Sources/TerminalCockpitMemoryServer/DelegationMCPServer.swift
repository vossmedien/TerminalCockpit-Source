import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

/// The Cockpit's coordinator tools for a Claude Code or Codex session: hand work to another
/// provider through the coordinator, report the result of such work, see the project's other
/// sessions and leave them a note.
struct DelegationMCPServer {
    let inbox: DelegationInbox
    let sessionID: String?
    let accountID: String?
    var coordinatorSourceID: String?
    /// Candidate worktrees of this server; tests name a throwaway folder so no run leaves one behind.
    var releaseWorktreeParent: URL?
    var executable = HelperExecutable.running // captured at start, before an install replaces the file

    func run() {
        MCPStdio.run(catalog: toolCatalog, handle)
    }

    private func handle(_ request: [String: Any]) {
        let id = request["id"]
        switch request["method"] as? String {
        case "initialize":
            MCPStdio.respond(id: id, result: [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": ["listChanged": true]], // announced after a HelperHandover
                "serverInfo": ["name": "terminal-cockpit", "version": "1.1.0"],
                "instructions": DelegationToolDefinitions.instructions + "\n\n" + schedulingInstructions,
            ])
        case "tools/list":
            MCPStdio.respond(id: id, result: ["tools": toolCatalog])
        case "tools/call":
            let params = request["params"] as? [String: Any] ?? [:]
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            MCPStdio.respond(id: id, result: call(params["name"] as? String, arguments: arguments))
        case "notifications/initialized", "notifications/cancelled", nil:
            break
        default:
            MCPStdio.respondError(id: id, code: -32601, message: "Method not found")
        }
    }

    func call(_ name: String?, arguments: [String: Any]) -> [String: Any] {
        executable.marked(evaluate(name, arguments: arguments))
    }

    private func evaluate(_ name: String?, arguments: [String: Any]) -> [String: Any] {
        do {
            let arguments = try declaredArguments(name, arguments: arguments)
            if let name, SchedulingToolDefinitions.operations.contains(where: { "cockpit_schedule_" + $0 == name }) {
                return try schedulingResult(name, arguments: arguments)
            }
            if let name, InboxDecisionToolDefinitions.names.contains(name) {
                return try inboxDecisionResult(name, arguments: arguments)
            }
            if name == DelegateCancelToolDefinitions.name {
                return try delegateCancelResult(arguments)
            }
            if name == "cockpit_delegate_reconcile" {
                return try delegationReconcile(arguments)
            }
            if name == CompletionToolDefinitions.name {
                return try completionsResult(arguments)
            }
            if name == WaitForToolDefinitions.name {
                return try waitForResult(arguments)
            }
            if name == BoardPulseToolDefinitions.name {
                return try boardPulseResult(arguments)
            }
            return try dispatch(name, arguments: arguments)
        } catch {
            return MCPStdio.text(error.localizedDescription, isError: true)
        }
    }

    private func dispatch(_ name: String?, arguments: [String: Any]) throws -> [String: Any] {
        switch name {
        case "cockpit_orchestrator_message":
            try orchestratorMessage(arguments)
        case "cockpit_orchestrator_status", "cockpit_note_status":
            try orchestratorStatus(arguments)
        case "cockpit_session_reopen", "cockpit_session_reopen_status", "cockpit_runtime_switch",
             "cockpit_runtime_switch_status", "cockpit_session_goal", "cockpit_session_goal_status",
             "cockpit_session_answer", "cockpit_session_answer_status", "cockpit_project_stop_release",
             "cockpit_project_stop_release_status", "cockpit_account_reserve", "cockpit_account_reserve_status",
             "cockpit_accounts":
            try steeringResult(name, arguments: arguments)
        case "cockpit_project_create", "cockpit_project_create_status", "cockpit_session_stop",
             "cockpit_session_stop_status", "cockpit_project_lead_campaign_result",
             "cockpit_bulk_goal_resume", "cockpit_bulk_goal_resume_status",
             "cockpit_session_project_move", "cockpit_session_project_move_status", "cockpit_orchestrator_task",
             "cockpit_project_update", "cockpit_project_update_status":
            try controlResult(name, arguments: arguments)
        case "cockpit_delegate":
            try MCPStdio.text(delegate(arguments))
        case "cockpit_delegation_status":
            try MCPStdio.text(delegationStatus(arguments))
        case "cockpit_report":
            try MCPStdio.text(report(Self.foldingPatchPaths(arguments)))
        case "cockpit_sessions", "cockpit_tasks":
            try workflowSessionResult(name, arguments: arguments)
        case "cockpit_note":
            try noteResult(arguments)
        default:
            try boardStatusOrUnknown(name, arguments: arguments)
        }
    }

    private func delegate(_ arguments: [String: Any]) throws -> String {
        let task = try requiredTask(arguments)
        var contract = try contract(arguments)
        let mode = try agentMode(arguments)
        contract.agentMode = mode
        let agent = try externalAgent(arguments)
        var request = try delegationRequestBase(
            arguments, task: task, contract: contract, mode: mode, agent: agent,
        )
        try validateAgentMode(mode, provider: request.provider)
        request.taskClass = try taskClass(arguments)
        request.placement = try placement(arguments)
        request.continues = try continues(arguments)
        try applyBoardTicket(arguments, to: &request)
        try applyAllowOverlap(arguments, to: &request)
        request.targetProject = try targetProject(arguments)
        request.externalAgentID = agent
        if arguments["keep_acceptance"] as? Bool == true {
            guard agent != nil else { throw DelegationToolError.invalid("keep_acceptance") }
            request.requesterAccepts = true
        }
        try applyDependencyPlan(arguments, to: &request)
        try inbox.save(ExternalDelegationReceipt(request: request))
        try inbox.submit(request)
        return acknowledgement(request, agent: agent) + waveBundlingNote(for: request)
            + Self.patchPathsWarning(for: request)
    }

    private func acknowledgement(_ request: DelegationRequest, agent: String?) -> String {
        if let agent {
            let acceptance = request.requesterAccepts == true ? "Die Abnahme bleibt bei dir."
                : "Abnahme: Projekt-Lead, ohne Lead der Orchestrator (keep_acceptance behält sie bei dir)."
            return "Auftrag \(request.id) als externer Auftrag von \(agent) angenommen (received). "
                + "Start nur im registrierten Projekt von \(request.targetProject == nil ? "cwd" : "target_project") "
                + "nach Freigaberegel. Stand/Ergebnis via cockpit_delegation_status (mit external_agent_id); "
                + "es kommt keine Nachricht. \(acceptance)\(Self.overlapNote(request)) Bei unknown nicht erneut senden."
        }
        return "Auftrag \(request.id) liegt beim Orchestrator (Anbieter/Account/Freigaberegel; YOLO automatisch). "
            + "Worker arbeitet im eigenen Git-Worktree; Ergebnis kommt als genau eine Nachricht. "
            + "Stand via cockpit_delegation_status.\(Self.overlapNote(request))"
    }

    private func validateAgentMode(_ mode: NativeAgentMode?, provider: String?) throws {
        guard mode == .teamwork, let provider = provider?.lowercased() else { return }
        guard ["claude", "antigravity"].contains(provider) else {
            throw DelegationToolError.invalid("agent_mode")
        }
    }

    private func requiredTask(_ arguments: [String: Any]) throws -> String {
        guard let task = nonEmpty(arguments["task"]) else { throw DelegationToolError.missing("task") }
        return task
    }

    private func contract(_ arguments: [String: Any]) throws -> DelegationContract {
        let contract = DelegationContract(
            acceptanceCriteria: strings(arguments["acceptance_criteria"]),
            ownedFiles: strings(arguments["owned_files"]), nonGoals: strings(arguments["non_goals"]),
            checkBudget: nonEmpty(arguments["check_budget"]),
            stopCondition: nonEmpty(arguments["stop_condition"]) ?? "",
            contextFiles: strings(arguments["context_files"]),
            provides: strings(arguments["provides"]), requires: strings(arguments["requires"]),
        )
        if let missing = contract.missingFields.first {
            throw DelegationToolError.missing(missing)
        }
        let invalidOwned = contract.invalidOwnedFiles
        guard invalidOwned.isEmpty else { throw DelegationToolError.ownedFilesWithoutPath(invalidOwned) }
        return contract
    }

    private func taskClass(_ arguments: [String: Any]) throws -> DelegationTaskClass? {
        guard let value = nonEmpty(arguments["task_class"]) else { return nil }
        guard let taskClass = DelegationTaskClass(rawValue: value.lowercased()) else {
            throw DelegationToolError.invalid("task_class")
        }
        return taskClass
    }

    private func placement(_ arguments: [String: Any]) throws -> DelegationPlacement? {
        guard let value = nonEmpty(arguments["placement"]) else { return nil }
        guard let placement = DelegationPlacement(rawValue: value.lowercased()) else {
            throw DelegationToolError.invalid("placement")
        }
        return placement
    }

    private func targetProject(_ arguments: [String: Any]) throws -> String? {
        guard let target = nonEmpty(arguments["target_project"]) else { return nil }
        guard target.hasPrefix("/") else { throw DelegationToolError.invalid("target_project") }
        return target
    }

    private func externalAgent(_ arguments: [String: Any]) throws -> String? {
        guard let agent = nonEmpty(arguments["external_agent_id"]) else { return nil }
        guard sessionID == nil, ExternalDelegationReceipt.isValidAgentID(agent),
              agent.caseInsensitiveCompare(DelegationInbox.boardStartAgentID) != .orderedSame else {
            throw DelegationToolError.invalid("external_agent_id")
        }
        guard let cwd = nonEmpty(arguments["cwd"]), cwd.hasPrefix("/") else { throw DelegationToolError.missing("cwd") }
        return agent
    }

    func nonEmpty(_ value: Any?) -> String? {
        let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}

extension DelegationMCPServer {
    func applyDependencyPlan(_ arguments: [String: Any], to request: inout DelegationRequest) throws {
        if let value = arguments["plan_id"] {
            guard let plan = value as? String, !plan.isEmpty else { throw DelegationToolError.invalid("plan_id") }
            request.planID = plan
        }
        if let value = arguments["depends_on"] {
            guard let dependencies = value as? [String] else { throw DelegationToolError.invalid("depends_on") }
            request.dependsOn = dependencies
        }
        try request.validateDependencies()
    }

    func projectLeadCampaignResult(_ arguments: [String: Any]) throws -> String {
        guard let campaign = UUID(uuidString: nonEmpty(arguments["campaign_request_id"]) ?? ""),
              let delivery = UUID(uuidString: nonEmpty(arguments["delivery_id"]) ?? ""),
              let project = UUID(uuidString: nonEmpty(arguments["project_id"]) ?? ""),
              let campaignIntent = nonEmpty(arguments["campaign_instruction_intent_id"]),
              let resultIntent = nonEmpty(arguments["result_instruction_intent_id"]),
              let outcome = nonEmpty(arguments["status"]).flatMap(DelegationOutcome.init(reported:)),
              let summary = nonEmpty(arguments["summary"]), let path = nonEmpty(arguments["path"]),
              let next = nonEmpty(arguments["next_step"]) else {
            throw DelegationToolError.invalid("projektlead-kampagnenergebnis")
        }
        let caller = try campaignResultCaller(arguments)
        guard let source = UUID(uuidString: caller.entry.id),
              let account = UUID(uuidString: caller.entry.accountID ?? ""),
              let thread = caller.entry.nativeThreadID else {
            throw DelegationToolError.invalid("projektlead-kampagnenergebnis")
        }
        try inbox.submit(ProjectLeadCampaignResult(
            campaignRequestID: campaign, deliveryID: delivery, projectID: .init(rawValue: project),
            sourceSessionID: .init(rawValue: source), sourceAccountID: .init(rawValue: account),
            sourceThreadID: thread, campaignInstructionIntentID: campaignIntent,
            resultInstructionIntentID: resultIntent, outcome: outcome, summary: summary, path: path, nextStep: next,
        ))
        return "Gebundenes Projektlauf-Ergebnis für \(delivery.uuidString) ist dauerhaft vorgemerkt. "
            + "Der Cockpit-Lead prüft Bindung und offene Worker, bevor das nächste Projekt startet."
    }

    private func campaignResultCaller(_ arguments: [String: Any]) throws -> SessionInsightCaller {
        let cwd = try requiredMessageText(arguments, "cwd")
        guard cwd.hasPrefix("/"), let accountID,
              let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current else {
            throw DelegationToolError.invalid("source")
        }
        let hints = SessionInsightHints(
            sessionID: sessionID, processAncestors: ProcessAncestry.ancestors(), accountID: accountID,
            workingDirectory: cwd,
        )
        guard let caller = SessionInsightCaller.resolve(hints, in: snapshot.sessions), caller.mayControl,
              caller.entry.accountID?.lowercased() == accountID.lowercased(), caller.entry.nativeThreadID != nil,
              URL(fileURLWithPath: caller.entry.workingDirectory).standardizedFileURL.resolvingSymlinksInPath().path
              == URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path else {
            throw DelegationToolError.invalid("source")
        }
        return caller
    }
}

enum DelegationToolError: LocalizedError {
    case missing(String)
    case invalid(String)
    case notFound(String)
    case ownedFilesWithoutPath([String])

    var errorDescription: String? {
        switch self {
        case let .missing(field): "Das Feld „\(field)“ fehlt."
        case let .invalid(field): "Das Feld „\(field)“ ist ungültig."
        case let .notFound(id): "Keine Quittung für \(id) mit dieser external_agent_id."
        case let .ownedFilesWithoutPath(entries): DelegationContract.ownedFilesRefusal(entries)
        }
    }
}
