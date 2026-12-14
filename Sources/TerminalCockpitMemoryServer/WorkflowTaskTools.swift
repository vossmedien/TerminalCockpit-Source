import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func workflowSessionResult(_ name: String?, arguments: [String: Any]) throws -> [String: Any] {
        if name == "cockpit_tasks" {
            return try workflowTasks(arguments)
        }
        return try sessions(arguments)
    }

    /// The unchanged text; with `structured: true` and a snapshot also `structuredContent` with the same
    /// page. Opt-in, because Codex passes a model only the structured JSON when it is present.
    func sessions(_ arguments: [String: Any]) throws -> [String: Any] {
        let scope = (arguments["scope"] as? String).flatMap(SessionInsightScope.init(rawValue:)) ?? .project
        let store = SessionInsightStore(inbox: inbox)
        let answer = SessionInsightQuery.result(
            store: store, hints: hints(arguments), scope: scope, filter: Self.sessionFilter(arguments),
            external: (arguments["external_agent_id"] as? String).map { !$0.isEmpty } ?? false,
        )
        var result = MCPStdio.text(answer.text)
        if arguments["structured"] as? Bool == true, let report = answer.report {
            result["structuredContent"] = try JSONSerialization.jsonObject(
                with: workflowTaskEncoder().encode(report.listingData),
            )
        }
        return result
    }

    func workflowTasks(_ arguments: [String: Any]) throws -> [String: Any] {
        guard arguments["action"] == nil || arguments["action"] is String else {
            throw WorkflowTaskControlError.invalid("action")
        }
        let action = arguments["action"] as? String ?? "list"
        switch action {
        case "list": return try workflowTaskList(arguments)
        case "status": return try workflowTaskStatus(arguments)
        case "archive": return try archiveWorkflowTask(arguments)
        case "archive_orphaned": return try workflowOrphanControl(arguments, action: .archiveOrphaned)
        case "unarchive": return try workflowOrphanControl(arguments, action: .unarchive)
        case "close_stalled": return try workflowOrphanControl(arguments, action: .closeStalled)
        default: throw WorkflowTaskControlError.invalid("action")
        }
    }

    private func workflowTaskList(_ arguments: [String: Any]) throws -> [String: Any] {
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let tasks = snapshot.workflowTasks else { throw SessionControlRefusal.cockpitNotRunning }
        let hints = hints(arguments)
        let caller = SessionInsightCaller.resolve(hints, in: snapshot.sessions)
        let project = SessionInsightScope.projectID(
            caller: caller, workingDirectory: hints.workingDirectory, entries: snapshot.sessions,
            repository: { CheckoutStatusProbe.commonDirectory(of: $0) },
        )?.lowercased()
        let scope = arguments["scope"] as? String ?? "project"
        guard ["all", "project"].contains(scope), scope == "all" || project != nil else {
            throw WorkflowTaskControlError.invalid("project")
        }
        let archived = try workflowTaskBool(arguments, "include_archived")
        let assignments = try workflowTaskBool(arguments, "include_assignments")
        let selected = tasks.filter {
            (scope == "all" || $0.projectIDs.contains(project ?? ""))
                && (archived || ($0.archivedAt == nil && $0.presence != "orphaned"))
                && (assignments || $0.origin != "sessionAssignment")
        }
        let stalled = stalledDelegations(in: snapshot.sessions, project: scope == "all" ? nil : project)
        return try workflowTaskJSON([
            "version": 1, "written_at": ISO8601DateFormatter().string(from: snapshot.writtenAt),
            "tasks": JSONSerialization.jsonObject(with: workflowTaskEncoder().encode(selected)),
            "stalled_delegations": JSONSerialization.jsonObject(with: workflowTaskEncoder().encode(stalled)),
            "meaning": "Read-only workflow projections. accepted means current criterion assessments; "
                + "native completion alone is not acceptance. Session checklists are not workflow contracts. "
                + "presence=orphaned: session tile closed or deleted and no process; hidden unless include_archived. "
                + "stalled_delegations: delegations that do not move on their own or ended without a result, "
                + "with reason and dependencies, read from their receipts.",
        ])
    }

    /// A session delegation names no project itself; its requester's or worker's tile does.
    func stalledDelegations(in sessions: [SessionInsightEntry], project: String?) -> [DelegationStall] {
        let projects = Dictionary(
            sessions.map { ($0.id.lowercased(), $0.projectID.lowercased()) }, uniquingKeysWith: { first, _ in first },
        )
        return inbox.stalledDelegations().filter { stall in
            guard let project else { return true }
            return stall.projectID?.lowercased() == project
                || [stall.requesterSessionID, stall.sessionID].contains {
                    $0.flatMap { projects[$0.lowercased()] } == project
                }
        }
    }

    private func archiveWorkflowTask(_ arguments: [String: Any]) throws -> [String: Any] {
        let caller = try storedOrchestratorCaller(arguments)
        let request = try workflowTaskRequest(arguments, caller: caller)
        let store = WorkflowTaskControlInbox(inbox: inbox)
        do {
            let receipt = try store.status(id: request.id, caller: caller)
            guard receipt.request.hasSameIntent(as: request) else { throw WorkflowTaskControlError.conflict }
            return try workflowTaskReceipt(receipt)
        } catch WorkflowTaskControlError.notFound {}
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let target = snapshot.workflowTasks?.first(where: { $0.id == request.taskID }),
              target.origin == "nativeGoal", target.projectIDs.contains(request.projectID),
              target.sessionID?.lowercased() == request.sessionID,
              target.accountID?.lowercased() == request.accountID, target.threadID == request.threadID,
              target.contractRevision == request.expectedContractRevision,
              target.sourceRevision == request.expectedSourceRevision,
              target.nativeGoalCreatedAt == request.expectedGoalCreatedAt,
              target.objective == request.expectedGoalObjective, target.archivedAt == nil else {
            throw WorkflowTaskControlError.stale
        }
        let hints = hints(arguments)
        if caller.isManaged {
            guard let source = SessionInsightCaller.resolve(hints, in: snapshot.sessions),
                  source.matchesNativeSource(caller) else { throw WorkflowTaskControlError.unauthorized }
        } else {
            _ = try controlAuthority(arguments)
        }
        try request.authorize(in: snapshot, controlToken: arguments["control_token"] as? String)
        return try workflowTaskReceipt(store.submit(request))
    }

    private func workflowTaskRequest(
        _ arguments: [String: Any], caller: OrchestratorMessageCaller,
    ) throws -> WorkflowTaskControlRequest {
        guard arguments.keys.contains("source_revision"),
              let createdAt = arguments["goal_created_at"] as? NSNumber,
              CFGetTypeID(createdAt) != CFBooleanGetTypeID(), createdAt.int64Value > 0,
              createdAt.doubleValue == Double(createdAt.int64Value),
              arguments["source_revision"] == nil || arguments["source_revision"] is String
              || arguments["source_revision"] is NSNull else { throw WorkflowTaskControlError.invalid("source") }
        let project = try requiredMessageText(arguments, "project_id").lowercased()
        var target = try WorkflowTaskInsightEntry(
            id: requiredMessageText(arguments, "task_id"), projectIDs: [project], origin: "nativeGoal",
            objective: requiredMessageText(arguments, "goal_objective", trim: false), sourceReference: "",
            contractRevision: requiredMessageText(arguments, "contract_revision"), phase: "acceptance",
            criteria: [], packageStatuses: [], snapshotCapturedAt: .distantPast, snapshotIsFresh: false,
        )
        target.sessionID = try requiredMessageText(arguments, "session_id")
        target.accountID = try requiredMessageText(arguments, "account_id")
        target.threadID = try requiredMessageText(arguments, "thread_id")
        target.sourceRevision = arguments["source_revision"] as? String
        target.nativeGoalCreatedAt = createdAt.int64Value
        return try .init(
            id: requiredMessageText(arguments, "request_id"), caller: caller, callerHints: hints(arguments),
            target: target, projectID: project, reason: requiredMessageText(arguments, "reason"),
            controlToken: SessionControlAuthority.controlToken(explicit: arguments["control_token"] as? String),
        )
    }

    private func workflowTaskBool(_ arguments: [String: Any], _ key: String) throws -> Bool {
        guard let value = arguments[key] else { return false }
        guard let enabled = value as? Bool else { throw WorkflowTaskControlError.invalid(key) }
        return enabled
    }

    func workflowTaskReceipt(_ receipt: WorkflowControlReceipt<some WorkflowControlIntent>) throws -> [String: Any] {
        let structured = try JSONSerialization.jsonObject(with: workflowTaskEncoder().encode(receipt))
        return try workflowTaskJSON(structured, isError: [.failed, .unknown].contains(receipt.phase))
    }

    func workflowTaskEncoder() -> JSONEncoder {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    func workflowTaskJSON(_ object: Any, isError: Bool = false) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        var result = MCPStdio.text(String(data: data, encoding: .utf8) ?? "", isError: isError)
        result["structuredContent"] = object
        return result
    }
}
