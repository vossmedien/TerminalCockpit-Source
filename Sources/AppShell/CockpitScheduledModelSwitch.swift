import AutomationDomain
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitScheduledOrchestratorExecution {
    static func requireModelSwitchTarget(
        _ sessions: [WorkspaceSession], action: OrchestratorAction, run: ScheduledRun?,
    ) throws {
        guard let run, action.kind == .switchModel else { return }
        guard sessions.count == 1, let session = sessions.first,
              session.id.rawValue == action.session.flatMap(UUID.init(uuidString:)) else {
            throw NativeControlError("Der geplante Modellwechsel braucht die genaue ursprüngliche Kachel-ID.")
        }
        try requireProject(session.projectID, run: run)
    }

    static func sameGoal(_ expected: CodexThreadGoalSnapshot?, _ current: CodexThreadGoalSnapshot?) -> Bool {
        switch (expected, current) {
        case (nil, nil): true
        case let (expected?, current?):
            expected.createdAt != nil && expected.createdAt == current.createdAt
                && expected.objective == current.objective && expected.tokenBudget == current.tokenBudget
        default: false
        }
    }
}

extension CockpitRootView {
    func switchScheduledNativeModel(
        _ session: WorkspaceSession, action: OrchestratorAction, context: ActionContext,
    ) async throws -> String {
        try CockpitScheduledOrchestratorExecution.requireModelSwitchTarget(
            [session],
            action: action,
            run: context.scheduledRun,
        )
        guard let reference = modelSwitchReference(for: session) else { throw SessionInputNotWanted() }
        let authorization = try await scheduledModelSwitchAuthorization(session, context: context)
        try await authorization.authorize()
        let selection = try await controlModel(action, account: session.accountID)
        try await authorization.authorize()
        if session.model != selection.model || session.reasoning != selection.reasoningEffort {
            try await applySessionModelSwitch(
                session, reference: reference, selection: selection, policy: .interruptActiveTurn,
                authorization: authorization,
            )
        }
        try await authorization.authorize()
        return "\(session.project) · \(session.session): \(selection.model)/\(selection.reasoningEffort) "
            + "am Originalthread konfiguriert; tatsächliches Turnmodell separat prüfen."
    }

    private func scheduledModelSwitchAuthorization(
        _ session: WorkspaceSession, context: ActionContext,
    ) async throws -> CockpitModelSwitchAuthorization {
        guard context.scheduledRun != nil, let renew = context.authorizeEffect,
              !session.isClaudeSession, let commands = sessionCommands, let thread = session.threadID,
              let controller = orchestration, let backend = controller.currentContext(forSession: session.id)?.identity,
              let runtime = runtimeStore.runtime(for: session.id),
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration else { throw SessionInputNotWanted() }
        let coordinator = controller.state.settings
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: session.id,
            project: session.projectID,
        )
        try await renew()
        guard let lease = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: backend)
        else { throw SessionInputNotWanted() }
        try await lease.validateBinding()
        let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
        guard goal == nil || goal?.createdAt != nil else { throw SessionInputNotWanted() }
        return CockpitModelSwitchAuthorization(
            session: session, runtime: runtime, process: process,
            renew: {
                try await renew(); try await lease.validateBinding()
                let current = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
                guard CockpitScheduledOrchestratorExecution.sameGoal(goal, current)
                else { throw SessionInputNotWanted() }
                try await lease.validateBinding()
            },
            binding: { state in
                orchestration === controller && controller.state.settings.orchestratorAccountID == coordinator
                    .orchestratorAccountID
                    && controller.state.settings.orchestratorThreadID == coordinator.orchestratorThreadID
                    && controller.state.settings.modelStrategy.selection == coordinator.modelStrategy.selection
                    && scheduledModelSwitchIsCurrent(
                        session, backend: backend, runtime: runtime, input: input, permit: permit,
                        workspace: state.workspace,
                    )
            },
        )
    }

    private func scheduledModelSwitchIsCurrent(
        _ session: WorkspaceSession, backend: OrchestrationSessionIdentity, runtime: WorkspaceSessionRuntime,
        input: UInt64, permit: CockpitGlobalStopPermit, workspace: RuntimeSwitchSourceBinding,
    ) -> Bool {
        !Task.isCancelled && CockpitGlobalStopPolicy.shared.isCurrent(permit)
            && isPrimaryWindow && didBootstrapWorkspace && !CockpitRunningSessionMemory.isTerminating
            && !CockpitRunningSessionMemory.isOrchestrationPausedByUser && !scopeStopped(session)
            && orchestration?.state.settings.mode == .steer && orchestration?.state.settings.enabled == true
            && orchestration?.isPaused == false && orchestration?.workAllowed() == true
            && orchestration?.currentContext(forSession: session.id)?.identity == backend
            && workspaceSessions.contains(where: {
                SessionGoalBinding(session).matches($0) && RuntimeSwitchSourceBinding($0) == workspace
            }) && runtimeStore.runtime(for: session.id) === runtime
            && runtime.lifecycle.userInputGeneration == input
            && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
            && accountController.accounts.contains(where: {
                $0.id == session.accountID && $0.status.permitsSessionCreation && $0.usageProvider != .deepseek
            })
            && orchestration?.state.settings.orchestratorAccountID.map {
                CockpitAccountWorkReserve.shared.blocked[$0] == nil
            } == true
    }
}
