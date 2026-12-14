import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import TerminalAPI

private struct RestartGoalRecoveryBinding {
    let session: WorkspaceSession
    let sessionID: SessionID
    let runtime: WorkspaceSessionRuntime
    let process: TerminalProcessIdentity
    let threadID: String
    let userInputGeneration: UInt64
    let permit: CockpitGlobalStopPermit
    let sourceBinding: RuntimeSwitchSourceBinding
}

extension CockpitRootView {
    /// A native read authorizes the exact goal. An original paused Goal resumes only through its
    /// retained backend lease; blocked Goals still require their native prompt and receipt.
    func recoverGoalAfterRestart(
        _ sessionID: SessionID, stillWanted: (@MainActor @Sendable () -> Bool)? = nil,
        expectedGoal: CodexThreadGoalSnapshot? = nil, explicitlyResumesGoal: Bool = false,
        restartAuthorization: GoalResumeAuthorization? = nil,
        authorizeEffect: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }), !session.isClaudeSession,
              let runtime = runtimeStore.runtime(for: sessionID), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration,
              let thread = session.threadID, let commands = sessionCommands else { throw SessionInputNotWanted() }
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: sessionID, project: session.projectID)
        let recovery = RestartGoalRecoveryBinding(
            session: session, sessionID: sessionID, runtime: runtime, process: process,
            threadID: thread, userInputGeneration: input, permit: permit,
            sourceBinding: RuntimeSwitchSourceBinding(session),
        )
        let current: @MainActor @Sendable () -> Bool = { restartRecoveryCurrent(recovery, stillWanted: stillWanted) }
        guard current(), await orchestration?.quotaPermitsGoalResume(accountID: session.accountID) ?? true,
              current() else { throw SessionInputNotWanted() }
        let goal = try await authorizedRestartGoal(
            session,
            threadID: thread,
            commands: commands,
            expectedGoal: expectedGoal,
            restartAuthorization: restartAuthorization,
            userInputGeneration: input,
            explicitlyResumesGoal: explicitlyResumesGoal,
            current: current,
        )
        if goal.state == .paused, !explicitlyResumesGoal {
            return try await resumePausedGoalAfterRestart(session, goal: goal, current: current)
        }
        return try await finishRestartGoalRecovery(
            session,
            runtime: runtime,
            threadID: thread,
            commands: commands,
            goal: goal,
            current: current,
            authorizeEffect: authorizeEffect,
        )
    }

    private func resumePausedGoalAfterRestart(
        _ session: WorkspaceSession, goal: CodexThreadGoalSnapshot,
        current: @escaping @MainActor @Sendable () -> Bool,
    ) async throws -> Bool {
        guard let thread = session.threadID, let connector = orchestrationConnector,
              let lease = try await connector.existingRetainedGoalLease(
                  accountID: session.accountID,
                  sessionID: session.id,
                  historyAccountID: session.effectiveHistoryAccountID,
                  threadID: thread,
              ) else { return false }
        try await lease.validateBinding()
        guard current() else { return false }
        let controller = orchestration
        guard try await lease.reactivate(expectedGoal: goal, authorize: { @MainActor in
            guard current(), await controller?.quotaPermitsGoalResume(accountID: session.accountID) == true,
                  current() else { throw SessionInputNotWanted() }
        }), current(), let after = try await lease.readGoal(), after.createdAt == goal.createdAt,
        after.objective == goal.objective, after.tokenBudget == goal.tokenBudget,
        after.state == .active, current()
        else { return false }
        CockpitRunningSessionMemory.forgetActiveGoal(session.id.rawValue)
        CockpitRunningSessionMemory.forgetObservedActiveGoal(session.id.rawValue)
        return true
    }

    private func authorizedRestartGoal(
        _ session: WorkspaceSession,
        threadID: String,
        commands: SessionCommandCoordinator,
        expectedGoal: CodexThreadGoalSnapshot?,
        restartAuthorization: GoalResumeAuthorization?,
        userInputGeneration: UInt64,
        explicitlyResumesGoal: Bool,
        current: @escaping @MainActor @Sendable () -> Bool,
    ) async throws -> CodexThreadGoalSnapshot {
        let restart = restartAuthorization ?? CockpitRunningSessionMemory.takeGoalAuthorization(session.id.rawValue)
        guard let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: threadID),
              expectedGoal.map({ $0 == goal }) ?? true, current(),
              GoalResumeAuthorization.permits(
                  goal,
                  session: session,
                  restart: restart,
                  manualPause: false,
                  userInputGeneration: userInputGeneration,
                  explicitlyResumesGoal: explicitlyResumesGoal,
                  hasNewInput: hasNewInputForBlockedGoal(session),
              ) else { throw SessionInputNotWanted() }
        return goal
    }

    private func restartRecoveryCurrent(
        _ binding: RestartGoalRecoveryBinding,
        stillWanted: (@MainActor @Sendable () -> Bool)?,
    ) -> Bool {
        !Task.isCancelled && (stillWanted?() ?? true) && CockpitGlobalStopPolicy.shared.isCurrent(binding.permit)
            && !scopeStopped(binding.session) && !CockpitManualGoalPauses.holds(binding.session)
            && CockpitAccountWorkReserve.shared.blocked[binding.session.accountID] == nil
            && workspaceSessions.contains { RuntimeSwitchSourceBinding($0) == binding.sourceBinding }
            && runtimeStore.runtime(for: binding.sessionID) === binding.runtime
            && binding.runtime.accountID == binding.session.accountID && binding.runtime.threadID == binding.threadID
            && binding.runtime.lifecycle.existingProcessIdentity == binding.process
            && binding.runtime.lifecycle.userInputGeneration == binding.userInputGeneration
    }

    private func finishRestartGoalRecovery(
        _ session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime,
        threadID: String,
        commands: SessionCommandCoordinator,
        goal: CodexThreadGoalSnapshot,
        current: @escaping @MainActor @Sendable () -> Bool,
        authorizeEffect: (@Sendable () async throws -> Void)?,
    ) async throws -> Bool {
        let activeTurn = try await commands.nativeTurnIsActive(accountID: session.accountID, threadID: threadID)
        guard current() else { throw SessionInputNotWanted() }
        if goal.state == .active, activeTurn {
            return false
        }
        return try await waitForGoalResumePrompt(
            session, runtime: runtime, expectedGoal: goal, current: current,
            authorizeEffect: authorizeEffect,
        )
    }
}
