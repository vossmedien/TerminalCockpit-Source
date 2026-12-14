import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionInsightFeature

extension CockpitRootView {
    /// Runs beside the existing stop/reopen consumers; no new polling loop or runtime.
    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runWorkflowTaskControlCycle() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace else { return true }
        let inbox = WorkflowTaskControlInbox(inbox: .standard)
        do {
            // Listed off the main thread; an unchanged inbox is not listed again (`InboxListingCache`).
            let receipts = try await Task.detached(priority: .utility) { try inbox.receipts() }.value
            for receipt in receipts {
                if receipt.phase == .applying {
                    _ = try inbox.transition(
                        id: receipt.request.id, expected: .applying, to: .unknown,
                        detail: "Consumer restarted during archive; inspect the task, never automatically replay.",
                    )
                } else if receipt.phase == .queued {
                    await executeWorkflowTaskControl(receipt.request, inbox: inbox)
                }
            }
            return receipts.contains { [.queued, .applying].contains($0.phase) }
        } catch {
            CockpitOrchestrationLog.logger.error("workflow-task-control receipt read/write failed")
            return true
        }
    }

    func executeWorkflowTaskControl(_ request: WorkflowTaskControlRequest, inbox: WorkflowTaskControlInbox) async {
        do {
            try request.validate()
            guard let controller = orchestration, let uuid = UUID(uuidString: request.taskID) else {
                throw WorkflowTaskControlError.stale
            }
            let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            try authorizeWorkflowTaskControl(request, permit: permit)
            _ = try inbox.transition(id: request.id, expected: .queued, to: .applying)
            let applied = await controller.archiveWorkflowTask(
                .init(rawValue: uuid), expectedContractRevision: request.expectedContractRevision,
                expectedSourceRevision: request.expectedSourceRevision, reason: request.reason,
                authorize: {
                    guard orchestration === controller else { throw WorkflowTaskControlError.stale }
                    try authorizeWorkflowTaskControl(request, permit: permit)
                },
            )
            _ = try inbox.transition(
                id: request.id, expected: .applying, to: applied ? .archived : .failed,
                detail: applied ? "Projection archived; original Goal and acceptance history retained."
                    : "Archive not confirmed; reread task, source and current policy before a new intent.",
            )
            if applied {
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

    private func authorizeWorkflowTaskControl(
        _ request: WorkflowTaskControlRequest, permit: CockpitGlobalStopPermit,
    ) throws {
        guard isPrimaryWindow, didBootstrapWorkspace else { throw WorkflowTaskControlError.unauthorized }
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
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
        let target = try workflowTaskControlTarget(request)
        try workflowTaskControlPolicy(target)
        if request.caller.isManaged {
            guard let source = workspaceSessions.first(where: {
                $0.id.rawValue.uuidString.lowercased() == request.caller.sessionID
                    && $0.accountID.rawValue.uuidString.lowercased() == request.caller.accountID
                    && $0.threadID == request.caller.threadID && $0.path == request.caller.cwd
            }) else { throw WorkflowTaskControlError.unauthorized }
            try workflowTaskControlPolicy(source)
        }
    }

    private func workflowTaskControlTarget(_ request: WorkflowTaskControlRequest) throws -> WorkspaceSession {
        guard let row = orchestration.map({ WorkflowTaskProjectionMemo.make(state: $0.state) })?.first(where: {
            $0.id.rawValue.uuidString.lowercased() == request.taskID
        }), !row.task.isArchived, row.task.source.kind == .nativeGoal,
        row.contractRevision == request.expectedContractRevision,
        row.task.source.revision == request.expectedSourceRevision,
        row.task.source.nativeGoalCreatedAt == request.expectedGoalCreatedAt,
        row.task.source.goal == request.expectedGoalObjective,
        let owner = row.task.responsibleSession,
        owner.sessionID.rawValue.uuidString.lowercased() == request.sessionID,
        owner.accountID.rawValue.uuidString.lowercased() == request.accountID,
        owner.projectID.rawValue.uuidString.lowercased() == request.projectID, owner.threadID == request.threadID,
        let session = workspaceSessions.first(where: {
            $0.id == owner.sessionID && $0.accountID == owner.accountID && $0.projectID == owner.projectID
                && $0.threadID == owner.threadID
        }) else { throw WorkflowTaskControlError.stale }
        return session
    }

    private func workflowTaskControlPolicy(_ session: WorkspaceSession) throws {
        try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
        guard !CockpitScopeStopCenter.shared.blocksRestore(session: session.id, project: session.projectID),
              accountController.accounts.contains(where: {
                  $0.id == session.accountID && $0.status.permitsSessionCreation
              }) else { throw WorkflowTaskControlError.unauthorized }
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
    }
}
