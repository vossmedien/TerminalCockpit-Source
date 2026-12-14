import AutomationDomain
import CoreDomain
import Foundation

extension CockpitRootView {
    /// SQL/native reads suspend. Renew UI-owned authority synchronously before each transport byte.
    func requireScheduledOrchestratorInstructionExecution(_ receipt: NativeInstructionReceipt) throws {
        guard receipt.authorizationScope == ScheduledOrchestratorInstruction.authorizationScope else { return }
        try requireScheduledInstructionPolicy(receipt)
        guard let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              Self.matchesNativeSession(receipt, actual: session), !scopeStopped(session) else {
            throw SessionInputNotWanted()
        }
        if receipt.launchPlan != nil, matchingWorkerHandoff(receipt) == nil {
            throw SessionInputNotWanted()
        }
    }

    /// A persisted child does not need another coordinator evaluation or a new dispatch grant.
    func scheduledOrchestratorInstructionAuthorization(
        _ action: ScheduledAction, _ run: ScheduledRun, _ receipt: NativeInstructionReceipt,
    ) async -> NativeInstructionReadiness {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit(), isPrimaryWindow, didBootstrapWorkspace,
              !CockpitRunningSessionMemory.isTerminating,
              !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
              !CockpitStopScope.pauses(action.target, latch: .shared),
              orchestration?.state.settings.enabled == true, orchestration?.state.settings.mode == .steer,
              orchestration?.isPaused == false else { return .wait("Die geplante Eingabe ist derzeit angehalten.") }
        guard ScheduledOrchestratorInstruction.owns(receipt, run: run) else {
            return .reject("Das ursprüngliche Ziel oder seine Freigabe ist nicht mehr gültig.")
        }
        guard CockpitAccountWorkReserve.shared.blocked[receipt.target.accountID] == nil else {
            return .wait("Die Accountreserve erlaubt derzeit keine geplante Eingabe.")
        }
        if receipt.launchPlan != nil, receipt.launchState != .bound {
            return scheduledWorkerInstructionReadiness(receipt)
        }
        guard let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              Self.matchesNativeSession(receipt, actual: session), !scopeStopped(session) else {
            return .reject("Das ursprüngliche Ziel wurde geändert oder gestoppt.")
        }
        let binding = SessionGoalBinding(session)
        let history = session.effectiveHistoryAccountID
        let readiness = await scheduledInstructionGoalReadiness(session, receipt: receipt)
        guard !Task.isCancelled, CockpitGlobalStopPolicy.shared.isCurrent(permit),
              !CockpitStopScope.pauses(action.target, latch: .shared),
              workspaceSessions.contains(where: {
                  binding.matches($0) && $0.effectiveHistoryAccountID == history
              }) else {
            return .reject("Die geplante Eingabe oder ihre Zielbindung ist nicht mehr freigegeben.")
        }
        do { try requireScheduledOrchestratorInstructionExecution(receipt) }
        catch { return .wait("Die ursprüngliche Eingabe ist derzeit angehalten oder noch nicht verbunden.") }
        return readiness
    }

    private func scheduledInstructionGoalReadiness(
        _ session: WorkspaceSession, receipt: NativeInstructionReceipt,
    ) async -> NativeInstructionReadiness {
        if receipt.goalRequest != nil {
            return await nativeGoalCreationReadiness(receipt, session: session)
        }
        if session.isClaudeSession {
            return .ready
        }
        guard let commands = sessionCommands, let thread = session.threadID else {
            return .wait("Der ursprüngliche native Thread ist noch nicht verbunden.")
        }
        do {
            if let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
               [.paused, .usageLimited, .budgetLimited].contains(goal.state) {
                return .wait("Das native Ziel ist pausiert oder hat sein Budget erreicht.")
            }
        } catch { return .wait("Das ursprüngliche native Ziel konnte noch nicht geprüft werden.") }
        return .ready
    }

    func requireScheduledInstructionPolicy(_ receipt: NativeInstructionReceipt) throws {
        guard receipt.authorizationScope == ScheduledOrchestratorInstruction.authorizationScope else { return }
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard !Task.isCancelled, isPrimaryWindow, didBootstrapWorkspace,
              !CockpitRunningSessionMemory.isTerminating,
              !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
              orchestration?.state.settings.enabled == true, orchestration?.state.settings.mode == .steer,
              orchestration?.isPaused == false else { throw SessionInputNotWanted() }
        try CockpitScopeStopLatch.shared.requireAllowed(
            session: receipt.target.sessionID, project: receipt.target.projectID,
        )
        try CockpitAccountWorkReserve.shared.requireWork(receipt.target.accountID)
        if let plan = receipt.launchPlan {
            guard workerParentMatches(plan),
                  try plan.permissions == orchestratorWorkerPermissions(
                      for: receipt.target.projectID, sessionID: receipt.target.sessionID,
                      provider: WorkerProvider.requested(plan.providerIdentifier),
                  ),
                  projectController.listedProjects.contains(where: {
                      $0.id == receipt.target.projectID && projectController.isReachable($0)
                  }) else { throw SessionInputNotWanted() }
        }
    }
}
