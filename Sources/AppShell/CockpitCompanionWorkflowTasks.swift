import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func archiveWorkflowTaskFromCompanion(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard command.action == .archiveWorkflowTask, let mutation = command.workflowTaskArchive,
              let original = command.targetBinding, let session = execution.target, let controller = orchestration,
              command.commandID == execution.permit.authentication.requestID,
              let runtime = runtimeStore.runtime(for: session.id), let input = runtime.lifecycle.userInputGeneration,
              let previous = companionWorkflowArchiveTask(command, controller: controller, session: session)
        else { return .targetGone }
        guard let observed = await originalCompanionObservation(
            for: session, expectedLeadBindingID: original.leadBindingID,
        ), original.matches(observed.binding) else { return .targetGone }
        let authorize = companionWorkflowArchiveAuthorization(
            command, execution: execution, session: session, controller: controller, previous: previous,
            runtime: runtime, input: input, observed: observed,
        )
        do { try authorize() } catch { return .notPermitted }
        let archived = await controller.archiveWorkflowTask(
            previous.id, expectedContractRevision: mutation.expectedContractRevision,
            expectedSourceRevision: mutation.expectedSourceRevision, reason: mutation.reason, authorize: authorize,
        )
        guard archived else { return execution.isCurrent ? .failed : .notPermitted }
        var receipt = CompanionCommandReceipt(
            commandID: command.commandID, binding: original, intentID: command.commandID.uuidString,
            phase: "verified", updatedAt: Date(),
        )
        receipt.source = "OrchestrationController/SQLite · workflow projection archive"
        receipt.actionSlotID = mutation.taskID.uuidString
        CockpitCompanion.shared.bridge.recordReceipt(receipt, for: command)
        CockpitCompanion.shared.bridge.explainCommand(
            command.commandID, "Aufgabenprojektion archiviert. Der native Goalstatus wurde nicht verändert.",
        )
        return nil
    }

    private func companionWorkflowArchiveTask(
        _ command: CompanionCommand, controller: OrchestrationController, session: WorkspaceSession,
    ) -> OrchestrationTask? {
        guard let mutation = command.workflowTaskArchive,
              let original = command.targetBinding, original.sessionID == session.id.rawValue,
              original.projectID == session.projectID.rawValue, original.accountID == session.accountID.rawValue,
              original.historyAccountID == session.effectiveHistoryAccountID.rawValue,
              original.threadID == session.threadID,
              let row = WorkflowTaskProjectionMemo.make(state: controller.state).first(where: {
                  $0.id.rawValue == mutation.taskID
              }), !row.task.isArchived, row.task.source.kind == .nativeGoal,
              row.contractRevision == mutation.expectedContractRevision,
              row.task.source.revision == mutation.expectedSourceRevision,
              let owner = row.task.responsibleSession, row.owner == owner,
              owner.sessionID == session.id, owner.projectID == session.projectID,
              owner.accountID == session.accountID, owner.threadID == session.threadID,
              controller.currentContext(forSession: session.id)?.identity == owner
        else { return nil }
        return row.task
    }

    private func companionWorkflowArchiveAuthorization(
        _ command: CompanionCommand, execution: CockpitCompanionExecution, session: WorkspaceSession,
        controller: OrchestrationController, previous: OrchestrationTask,
        runtime: WorkspaceSessionRuntime, input: UInt64, observed: CockpitCompanionBindingSnapshots.Observation,
    ) -> @MainActor () throws -> Void {
        {
            try execution.require()
            try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
            try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
            guard orchestration === controller, observed.isCurrent(), observed.nativeWork.isFresh(),
                  command.targetBinding?.matches(observed.binding) == true,
                  CompanionCommandValidator.rejection(for: command, level: .steer, alreadyProcessed: false) == nil,
                  runtimeStore.runtime(for: session.id) === runtime, runtime.lifecycle.userInputGeneration == input,
                  accountController.accounts.contains(where: {
                      $0.id == session.accountID && $0.status.permitsSessionCreation
                  }), projectController.listedProjects.contains(where: {
                      $0.id == session.projectID && $0.canonicalPath == command.targetBinding?.projectPath
                          && projectController.isReachable($0)
                  }), CockpitWorktrees.project(
                      containing: URL(fileURLWithPath: session.path), projects: projectController.listedProjects,
                  )?.id == session.projectID,
                  companionWorkflowArchiveTask(command, controller: controller, session: session) == previous
            else { throw CompanionEnvelopeFailure.invalidIdentity }
        }
    }
}
