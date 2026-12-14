import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitScheduledOrchestratorExecution {
    static func requirePauseTarget(
        _ sessions: [WorkspaceSession], action: OrchestratorAction, run: ScheduledRun?,
    ) throws {
        guard let run, action.kind == .pauseSession else { return }
        guard sessions.count == 1, let session = sessions.first,
              session.id.rawValue == action.session.flatMap(UUID.init(uuidString:)) else {
            throw NativeControlError("Die geplante Pause braucht die genaue ursprüngliche Kachel-ID.")
        }
        try requireProject(session.projectID, run: run)
    }
}

extension CockpitRootView {
    /// Reuse native pause authorization; retain the exact backend independently of its frontend.
    func pauseScheduledNativeSession(_ session: WorkspaceSession, context: ActionContext?) async throws -> String {
        guard let run = context?.scheduledRun, let originalAuthorize = context?.authorizeEffect,
              !session.isClaudeSession, let commands = sessionCommands, let thread = session.threadID,
              let backend = orchestration?.currentContext(forSession: session.id)?.identity else {
            throw NativeControlError("Die geplante Pause hat keinen gebundenen ursprünglichen nativen Thread.")
        }
        try CockpitScheduledOrchestratorExecution.requireProject(session.projectID, run: run)
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let runtime = runtimeStore.runtime(for: session.id)
        let requireBinding = try scheduledPauseLiveBinding(session, backend: backend, runtime: runtime, permit: permit)
        try requireBinding()
        guard let lease = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: backend)
        else { throw SessionInputNotWanted() }
        let authorize: @Sendable () async throws -> Void = { @MainActor in
            try await originalAuthorize()
            try await lease.validateBinding()
            try requireBinding()
        }
        try await commands.pauseForWorkReserve(accountID: session.accountID, threadID: thread, authorize: authorize)
        // The native call suspends; renew the original grant and both identities before the interrupt.
        try await authorize()
        let receipt = try await interruptRunningTurn(session, authorize: authorize)
        return "\(session.project) · \(session.session): Pause an den ursprünglichen nativen Thread zugestellt. "
            + receipt.detail
    }

    private func scheduledPauseLiveBinding(
        _ session: WorkspaceSession, backend: OrchestrationSessionIdentity, runtime: WorkspaceSessionRuntime?,
        permit: CockpitGlobalStopPermit,
    ) throws -> @MainActor @Sendable () throws -> Void {
        let lifecycle = runtime?.lifecycle
        let pid = lifecycle?.processIdentifier
        let frontend = codexCLIIdentifier(session.id)
        let inputGeneration = lifecycle?.userInputGeneration
        guard pid == nil || frontend != nil else { throw SessionInputNotWanted() }
        return {
            try Task.checkCancellation()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
            guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating,
                  orchestration?.state.settings.mode == .steer,
                  orchestration?.currentContext(forSession: session.id)?.identity == backend,
                  workspaceSessions.contains(where: {
                      SessionGoalBinding(session).matches($0)
                          && RuntimeSwitchSourceBinding(session) == RuntimeSwitchSourceBinding($0)
                  }), runtimeStore.runtime(for: session.id) === runtime,
                  lifecycle?.processIdentifier == pid, lifecycle?.userInputGeneration == inputGeneration,
                  codexCLIIdentifier(session.id) == frontend else { throw SessionInputNotWanted() }
        }
    }
}
