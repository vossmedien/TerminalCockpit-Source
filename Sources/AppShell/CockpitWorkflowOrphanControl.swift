import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionInsightFeature

extension CockpitRootView {
    /// Applies queued `cockpit_tasks archive_orphaned|unarchive` intents beside the archive consumer.
    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runWorkflowOrphanControlCycle() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace else { return true }
        let inbox = WorkflowOrphanControlInbox(inbox: .standard)
        do {
            let receipts = try await Task.detached(priority: .utility) { try inbox.receipts() }.value
            for receipt in receipts {
                if receipt.phase == .applying {
                    _ = try inbox.transition(
                        id: receipt.request.id, expected: .applying, to: .unknown,
                        detail: "Consumer restarted while applying; list the tasks, never automatically replay.",
                    )
                } else if receipt.phase == .queued {
                    await executeWorkflowOrphanControl(receipt.request, inbox: inbox)
                }
            }
            return receipts.contains { [.queued, .applying].contains($0.phase) }
        } catch {
            CockpitOrchestrationLog.logger.error("workflow-orphan-control receipt read/write failed")
            return true
        }
    }

    private func executeWorkflowOrphanControl(
        _ request: WorkflowOrphanControlRequest, inbox: WorkflowOrphanControlInbox,
    ) async {
        do {
            try request.validate()
            guard let controller = orchestration else { throw WorkflowTaskControlError.stale }
            _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            try authorizeWorkflowOrphanControl(request)
            guard request.action != .closeStalled else {
                return try await applyStallClose(request, inbox: inbox)
            }
            let targets = try workflowOrphanTargets(request)
            _ = try inbox.transition(id: request.id, expected: .queued, to: .applying)
            let actor = "mcp:\(request.caller.sessionID.prefix(24))"
            let changed = request.action == .archiveOrphaned
                ? await controller.archiveOrphanedTasks(
                    targets, projectID: nil, present: presentSessionIDs(), reason: request.reason, actor: actor,
                )
                : await controller.unarchiveOrphanedTasks(targets, projectID: nil, reason: request.reason, actor: actor)
            _ = try inbox.transition(
                id: request.id, expected: .applying,
                to: changed.isEmpty ? .failed : request.action == .archiveOrphaned ? .archived : .restored,
                // Requests allow 1000 tasks; listing their UUIDs exceeds the receipt's 8 KiB cap.
                // The request retains the selected IDs; read cockpit_tasks for each current state.
                detail: "\(changed.count) of \(targets.count) tasks changed; list tasks for current state.",
            )
            if !changed.isEmpty {
                await publishSessionInsight()
            }
        } catch {
            guard let receipt = try? inbox.receipt(id: request.id),
                  [.queued, .applying].contains(receipt.phase) else { return }
            _ = try? inbox.transition(
                id: request.id, expected: receipt.phase, to: receipt.phase == .queued ? .failed : .unknown,
                detail: (error as? WorkflowTaskControlError)?.errorDescription
                    ?? String(reflecting: type(of: error)),
            )
        }
    }

    private func authorizeWorkflowOrphanControl(_ request: WorkflowOrphanControlRequest) throws {
        var snapshot = SessionInsightSnapshot(
            writtenAt: Date(), appProcess: CockpitSessionInsight.appProcess,
            appStartedAt: CockpitSessionInsight.appStartedAt, sessions: sessionInsightEntries(),
        )
        snapshot.externalAgentsMayControlSessions = ExternalAgentControlSetting.isOn
        snapshot.externalControlTokenHash = ExternalAgentControlSetting.isOn
            ? ExternalControlToken.hash : nil
        try request.authorize(
            in: snapshot, controlToken: !request.caller.isManaged && ExternalAgentControlSetting.isOn
                ? ExternalControlToken.current() : nil,
        )
        if request.caller.isManaged, !workspaceSessions.contains(where: {
            $0.id.rawValue.uuidString.lowercased() == request.caller.sessionID
                && $0.accountID.rawValue.uuidString.lowercased() == request.caller.accountID
                && $0.threadID == request.caller.threadID && $0.path == request.caller.cwd
        }) {
            throw WorkflowTaskControlError.unauthorized
        }
    }

    /// The same project mapping and presence the published list showed; named tasks must all qualify.
    private func workflowOrphanTargets(_ request: WorkflowOrphanControlRequest) throws -> Set<OrchestrationTaskID> {
        guard let orchestration else { throw WorkflowTaskControlError.stale }
        let context = WorkflowPortfolioContext(
            projects: projectController.projects, sessions: workspaceSessions, present: presentSessionIDs(),
            coordinatorThread: orchestration.state.settings.orchestratorThreadID,
        )
        let named = !request.taskIDs.isEmpty // handed-over tasks only when named explicitly, never in a batch
        let qualifying = WorkflowTaskProjectionMemo.make(state: orchestration.state).filter { row in
            context.projectIDs(row).contains { $0.rawValue.uuidString.lowercased() == request.projectID }
                && (request.action == .archiveOrphaned
                    ? context.presence(row) == .orphaned || (named && context.presence(row) == .handedOver)
                    : row.task.orphanArchive != nil && row.task.isArchived)
        }
        let ids = Set(qualifying.map { $0.id.rawValue.uuidString.lowercased() })
        guard !ids.isEmpty, request.taskIDs.allSatisfy(ids.contains) else { throw WorkflowTaskControlError.stale }
        let selected = request.taskIDs.isEmpty ? qualifying : qualifying.filter {
            request.taskIDs.contains($0.id.rawValue.uuidString.lowercased())
        }
        return Set(selected.map(\.id))
    }
}
