import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

/// `cockpit_tasks action=archive_orphaned|unarchive`: a durable, caller-bound intent the app applies.
extension DelegationMCPServer {
    func workflowTaskStatus(_ arguments: [String: Any]) throws -> [String: Any] {
        let id = try requiredMessageText(arguments, "request_id")
        let caller = try storedOrchestratorCaller(arguments)
        do {
            return try workflowTaskReceipt(WorkflowTaskControlInbox(inbox: inbox).status(id: id, caller: caller))
        } catch WorkflowTaskControlError.notFound {
            return try workflowTaskReceipt(WorkflowOrphanControlInbox(inbox: inbox).status(id: id, caller: caller))
        }
    }

    func workflowOrphanControl(
        _ arguments: [String: Any], action: WorkflowOrphanControlRequest.Action,
    ) throws -> [String: Any] {
        let caller = try storedOrchestratorCaller(arguments)
        guard arguments["task_ids"] == nil || arguments["task_ids"] is [String] else {
            throw WorkflowTaskControlError.invalid("task_ids")
        }
        let request = try WorkflowOrphanControlRequest(
            id: requiredMessageText(arguments, "request_id"), action: action, caller: caller,
            callerHints: hints(arguments), projectID: requiredMessageText(arguments, "project_id"),
            taskIDs: arguments["task_ids"] as? [String] ?? [], reason: requiredMessageText(arguments, "reason"),
            controlToken: SessionControlAuthority.controlToken(explicit: arguments["control_token"] as? String),
        )
        let store = WorkflowOrphanControlInbox(inbox: inbox)
        do {
            let receipt = try store.status(id: request.id, caller: caller)
            guard receipt.request.hasSameIntent(as: request) else { throw WorkflowTaskControlError.conflict }
            return try workflowTaskReceipt(receipt)
        } catch WorkflowTaskControlError.notFound {}
        guard let snapshot = SessionInsightStore(inbox: inbox).read(), snapshot.freshness() == .current,
              let tasks = snapshot.workflowTasks else { throw SessionControlRefusal.cockpitNotRunning }
        if request.action == .closeStalled {
            try requireStallTargets(request, sessions: snapshot.sessions)
        } else {
            try Self.requireOrphanTargets(request, tasks: tasks)
        }
        if caller.isManaged {
            guard let source = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions),
                  source.matchesNativeSource(caller) else { throw WorkflowTaskControlError.unauthorized }
        } else {
            _ = try controlAuthority(arguments)
        }
        try request.authorize(in: snapshot, controlToken: arguments["control_token"] as? String)
        return try workflowTaskReceipt(store.submit(request))
    }

    /// Named tasks must belong to the project and be in the state the action changes; a batch needs one.
    static func requireOrphanTargets(
        _ request: WorkflowOrphanControlRequest,
        tasks: [WorkflowTaskInsightEntry],
    ) throws {
        let named = !request.taskIDs.isEmpty // handed-over tasks only when named explicitly, never in a batch
        let matching = tasks.filter { task in
            task.projectIDs.contains(request.projectID) && (request.action == .archiveOrphaned
                ? task.archivedAt == nil && (task.presence == "orphaned" || (named && task.presence == "handedOver"))
                : task.archivedAt != nil && task.orphanArchiveReason != nil)
        }
        let ids = Set(matching.map(\.id))
        guard !matching.isEmpty, request.taskIDs.allSatisfy(ids.contains) else { throw WorkflowTaskControlError.stale }
    }
}
