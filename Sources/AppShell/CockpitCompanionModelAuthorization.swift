import CodexAPI
import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    func companionModelAuthorization(
        _ session: WorkspaceSession, command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async throws -> CockpitModelSwitchAuthorization {
        let controller = orchestration
        let backend = controller?.currentContext(forSession: session.id)?.identity
        guard let original = command.targetBinding, let change = command.modelChange, change.goalID == nil,
              let commands = sessionCommands, let thread = session.threadID,
              let runtime = runtimeStore.runtime(for: session.id),
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration,
              let lease = try await commands.nativeWorkReadLease(
                  accountID: session.accountID, threadID: thread, sessionID: session.id,
              ), lease.sessionID == session.id, lease.accountID == session.accountID,
              lease.historyAccountID == session.effectiveHistoryAccountID, lease.threadID == thread,
              lease.runtimeIdentifier == original.backendGeneration,
              backend.map({
                  CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: $0)
              }) ?? true else { throw SessionInputNotWanted() }
        let goal = try await companionModelOriginalGoal(lease, change: change)
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: session.id,
            project: session.projectID,
        )
        try await execution.requireForEffect()
        guard await originalCompanionBinding(matching: original).map({ original.matches($0) }) == true
        else { throw SessionInputNotWanted() }
        return CockpitModelSwitchAuthorization(
            session: session, runtime: runtime, process: process,
            renew: {
                try await execution.requireForEffect()
                try await lease.validateBinding()
                let current = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
                guard CockpitScheduledOrchestratorExecution.sameGoal(goal, current)
                else { throw SessionInputNotWanted() }
                try await lease.validateBinding()
            },
            binding: { state in
                companionModelSourceIsCurrent(
                    session, command: command, execution: execution, runtime: runtime,
                    input: input, permit: permit, workspace: state.workspace, context: (controller, backend),
                )
            },
        )
    }

    private func companionModelOriginalGoal(
        _ lease: NativeWorkReadLease, change: CompanionModelChange,
    ) async throws -> CodexThreadGoalSnapshot? {
        guard let native = try await lease.snapshot(), native.goalWasRead,
              Self.companionModelGoalMatches(change, goal: native.goal) else { throw SessionInputNotWanted() }
        return native.goal
    }

    static func companionModelGoalMatches(_ change: CompanionModelChange, goal: CodexThreadGoalSnapshot?) -> Bool {
        guard change.goalID == nil else { return false }
        guard let goal else { return change.goalCreatedAt == nil }
        guard let created = goal.createdAt else { return false }
        return change.goalCreatedAt == Date(timeIntervalSince1970: Double(created))
    }

    private func companionModelSourceIsCurrent(
        _ session: WorkspaceSession, command: CompanionCommand, execution: CockpitCompanionExecution,
        runtime: WorkspaceSessionRuntime, input: UInt64, permit: CockpitGlobalStopPermit,
        workspace: RuntimeSwitchSourceBinding,
        context: (controller: OrchestrationController?, identity: OrchestrationSessionIdentity?),
    ) -> Bool {
        guard orchestration === context.controller,
              orchestration?.currentContext(forSession: session.id)?.identity == context.identity,
              let original = command.targetBinding, let change = command.modelChange,
              execution.isCurrent, CockpitGlobalStopPolicy.shared.isCurrent(permit), !scopeStopped(session),
              isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              runtimeStore.runtime(for: session.id) === runtime,
              runtime.lifecycle.userInputGeneration == input,
              workspaceSessions.contains(where: {
                  SessionGoalBinding(session).matches($0) && Self.sameCompanionInstructionBinding(session, $0)
                      && RuntimeSwitchSourceBinding($0) == workspace
              }), CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
              accountController.accounts
              .contains(where: { $0.id == session.accountID && $0.status.permitsSessionCreation }),
              CompanionCommandValidator.rejection(for: command, level: .steer, alreadyProcessed: false) == nil,
              companionModelChoiceIsAvailable(for: session, binding: original, change: change)
        else { return false }
        let lead = orchestration?.projectLead(for: session.projectID)
        let leadID: UUID? = if let lead, lead.sessionID == session.id, lead.accountID == session.accountID,
                               lead.historyAccountID == session.effectiveHistoryAccountID,
                               lead.threadID == session.threadID {
            lead.id
        } else {
            nil
        }
        return leadID == original.leadBindingID
    }
}
