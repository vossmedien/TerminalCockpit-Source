import AutomationDomain
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SchedulingFeature

extension CockpitScheduledOrchestratorExecution {
    static func requireGoalResumeTarget(
        _ sessions: [WorkspaceSession], action: OrchestratorAction, run: ScheduledRun?,
    ) throws {
        guard let run, action.kind == .resumeGoal else { return }
        guard sessions.count == 1, let session = sessions.first,
              session.id.rawValue == action.session.flatMap(UUID.init(uuidString:)) else {
            throw NativeControlError("Die geplante Goalfortsetzung braucht die genaue ursprüngliche Kachel-ID.")
        }
        try requireProject(session.projectID, run: run)
    }

    static func goalResumeDelivery(
        _ run: ScheduledRun, parent: ScheduledDelivery, receipts: [SessionReopenReceipt],
    ) -> ScheduledDelivery {
        guard case let .resultSubmitted(parentID, detail) = parent else { return parent }
        let children = receipts.filter { $0.request.scheduledGoalResume?.runID == run.id }
        guard !children.isEmpty else { return parent }
        guard parentID == requestID(run).uuidString, children.allSatisfy({ receipt in
            guard let grant = receipt.request.scheduledGoalResume else { return false }
            return grant.scheduleID == run.scheduleID && grant.scheduleRevision == run.scheduleRevision
                && grant.parentRequestID == requestID(run)
                && (run.actionSnapshot.target == .orchestrator(projectID: nil)
                    || run.actionSnapshot.target == .orchestrator(projectID: grant.backendIdentity.projectID))
        }), Set(children.compactMap { $0.request.scheduledGoalResume?.actionIndex }).count == children.count else {
            return .unknown(
                "Die ursprünglichen Resumequittungen sind nicht eindeutig; kein erneuter Versand.",
                receiptID: parentID,
            )
        }
        if children.contains(where: { $0.phase == .unknown }) {
            return .unknown(
                "Native Goalfortsetzung ungeklärt; Original prüfen, keine Wiederholung.",
                receiptID: parentID,
            )
        }
        if children.contains(where: { $0.phase == .refused }) {
            return .failed("Die ursprüngliche native Goalfortsetzung wurde abgewiesen.")
        }
        if children.contains(where: { [.queued, .opening].contains($0.phase) }) {
            return .working(receiptID: parentID)
        }
        return .resultSubmitted(receiptID: parentID, detail: detail + "\nOriginale native Resumequittungen bestätigt.")
    }
}

extension CockpitRootView {
    func reconcileScheduledGoalResumeChildren(
        _ run: ScheduledRun,
        parent: ScheduledDelivery,
    ) async -> ScheduledDelivery {
        guard case .resultSubmitted = parent else { return parent }
        do {
            let inbox = SessionReopenInbox(inbox: .standard, resumesGoal: true)
            let receipts = try await Task.detached(priority: .utility) { try inbox.receipts() }.value
            return CockpitScheduledOrchestratorExecution.goalResumeDelivery(run, parent: parent, receipts: receipts)
        } catch {
            return .unknown(
                "Originale Resumequittungen nicht lesbar; kein erneuter Versand.",
                receiptID: CockpitScheduledOrchestratorExecution.requestID(run).uuidString,
            )
        }
    }

    func queueScheduledGoalResumeForCoordinator(
        _ session: WorkspaceSession, action: OrchestratorAction, context: ActionContext,
    ) async throws -> String {
        let request = try await scheduledGoalResumeRequest(session, action: action, context: context)
        return try await queuedGoalResumeControlReceipt(session, request: request)
    }

    /// Keep the original run in the existing inbox instead of retaining a callback across restart.
    func scheduledGoalResumeRequest(
        _ session: WorkspaceSession, action: OrchestratorAction, context: ActionContext,
    ) async throws -> SessionReopenRequest {
        guard let run = context.scheduledRun, let authorize = context.authorizeEffect,
              !session.isClaudeSession, let scheduling = automation?.scheduling, let commands = sessionCommands,
              let thread = session.threadID,
              let backend = orchestration?.currentContext(forSession: session.id)?.identity else {
            throw SessionInputNotWanted()
        }
        let current = try scheduledGoalResumeLiveBinding(session, backend: backend)
        try await authorize()
        guard let lease = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: backend)
        else { throw SessionInputNotWanted() }
        try await lease.validateBinding()
        guard current(), let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
        else { throw SessionInputNotWanted() }
        let request = try Self.goalResumeControlRequest(action, session: session, goal: goal)
        let grant = try await scheduling.scheduledGoalResumeGrant(
            run, actionIndex: context.actionIndex, backend: backend,
            historyAccountID: session.effectiveHistoryAccountID, tokenBudget: goal.tokenBudget,
        )
        try await authorize()
        try await lease.validateBinding()
        guard current() else { throw SessionInputNotWanted() }
        return try request.authorizingScheduledResume(grant)
    }

    /// Reconstruct only this durable child. A chat answer never authorizes another model dispatch.
    func scheduledGoalResumeAuthorization(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws -> (
        authorize: (@Sendable () async throws -> Void)?, current: @MainActor @Sendable () -> Bool,
    ) {
        guard let grant = request.scheduledGoalResume else { return (nil, { true }) }
        _ = try request.authorizingScheduledResume(grant)
        guard !session.isClaudeSession, session.effectiveHistoryAccountID == grant.historyAccountID,
              let scheduling = automation?.scheduling, let commands = sessionCommands,
              let thread = session.threadID else { throw SessionInputNotWanted() }
        let current = try scheduledGoalResumeLiveBinding(session, backend: grant.backendIdentity)
        guard let lease = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(
            lease, session: session, backend: grant.backendIdentity,
        ), current() else { throw SessionInputNotWanted() }
        return ({ @MainActor in
            let receipt = try await Task.detached(priority: .utility) { try inbox.status(id: request.id) }.value
            guard receipt.request.hasSameIntent(as: request), [.queued, .opening].contains(receipt.phase)
            else { throw SessionInputNotWanted() }
            let run = try await scheduling.requireGoalResumeExecutionAuthorization(grant)
            guard case .ready = scheduledOrchestratorReadiness(run.actionSnapshot, run, checkingBusy: false)
            else { throw SessionInputNotWanted() }
            try await lease.validateBinding()
            guard current() else { throw SessionInputNotWanted() }
        }, current)
    }

    private func scheduledGoalResumeLiveBinding(
        _ session: WorkspaceSession, backend: OrchestrationSessionIdentity,
    ) throws -> @MainActor @Sendable () -> Bool {
        guard let controller = orchestration, let runtime = runtimeStore.runtime(for: session.id),
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration,
              let frontend = codexCLIIdentifier(session.id),
              backend.sessionID == session.id, backend.projectID == session.projectID,
              backend.accountID == session.accountID, backend.threadID == session.threadID else {
            throw SessionInputNotWanted()
        }
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: session.id,
            project: session.projectID,
        )
        let source = RuntimeSwitchSourceBinding(session)
        let configuration = controller.state.settings.modelStrategy.selection
        let account = controller.state.settings.orchestratorAccountID
        let thread = controller.state.settings.orchestratorThreadID
        return {
            !Task.isCancelled && CockpitGlobalStopPolicy.shared.isCurrent(permit)
                && isPrimaryWindow && didBootstrapWorkspace && !CockpitRunningSessionMemory.isTerminating
                && !CockpitRunningSessionMemory.isOrchestrationPausedByUser
                && !scopeStopped(session) && !CockpitManualGoalPauses.holds(session)
                && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                && account.map { CockpitAccountWorkReserve.shared.blocked[$0] == nil } == true
                && orchestration === controller && controller.state.settings.enabled
                && controller.state.settings.mode == .steer && controller.workAllowed() && controller.isPaused == false
                && controller.state.settings.orchestratorAccountID == account
                && controller.state.settings.orchestratorThreadID == thread
                && controller.state.settings.modelStrategy.selection == configuration
                && controller.currentContext(forSession: session.id)?.identity == backend
                && workspaceSessions.contains { SessionGoalBinding(session).matches($0)
                    && RuntimeSwitchSourceBinding($0) == source
                }
                && runtimeStore.runtime(for: session.id) === runtime
                && runtime.accountID == session.accountID && runtime.threadID == session.threadID
                && runtime.lifecycle.existingProcessIdentity == process
                && runtime.lifecycle.userInputGeneration == input && codexCLIIdentifier(session.id) == frontend
        }
    }
}
