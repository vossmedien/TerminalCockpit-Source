import CoreDomain
import Foundation
import OrchestrationFeature
import TerminalAPI
import TerminalSwiftTermAdapter

extension CockpitRootView {
    /// Runs with the delegation cycle; global pause does not revoke session assignment.
    func reconcileSupervision() async {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              let orchestration, !workspaceSessions.isEmpty else { return }
        await assignWorkspaceSessions()
        let activeCLIIdentities = Set(workspaceSessions.compactMap { session in
            guard !session.isClaudeSession, session.threadID != nil,
                  let identifier = codexCLIIdentifier(session.id) else { return nil as OrchestrationSessionIdentity? }
            return automaticAssignmentContext(session, runtimeIdentifier: identifier).identity
        })
        await CodexCLIOrchestrationWorkers.shared.retain(activeCLIIdentities)
        for session in workspaceSessions {
            await reconcileSupervision(of: session, controller: orchestration)
        }
    }

    private func reconcileSupervision(of session: WorkspaceSession, controller: OrchestrationController) async {
        guard CockpitResourceComposition.shared.permitsMaterialization(session.id) else { return }
        await restoreDormantLeadForSupervision(session)
        let process = runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity
        let route = CockpitPersistentTerminals.supervisionRoute(for: session, process: process)
        guard let threadID = session.threadID,
              threadID != controller.state.settings.orchestratorThreadID,
              !CockpitRestoreInFlight.sessions.contains(session.id),
              route != .unavailable,
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else { return }
        if route == .reattachManagedBackend {
            guard await reattachRetainedCodexBackend(session) else { return }
            do { try await superviseRetainedCodexSession(session) }
            catch { controller.reportConnectionError(error) }
            return
        }
        if let connected = controller.connectedIdentity(sessionID: session.id, accountID: session.accountID),
           connected.threadID == threadID,
           let context = controller.currentContext(forSession: session.id),
           context.permissions == session.permissions,
           context.workingDirectory == URL(fileURLWithPath: session.path),
           context.model?.model == session.model, context.model?.reasoningEffort == session.reasoning,
           !connected.runtimeIdentifier.hasPrefix("codex-cli-")
           || connected.runtimeIdentifier == codexCLIIdentifier(session.id) {
            await controller.reselect(connected)
        } else if session.isClaudeSession {
            await superviseClaudeSession(session, selecting: true)
        } else if CockpitPersistentTerminals.hasSessionServer(for: session) {
            do { try await superviseRetainedCodexSession(session) }
            catch { controller.reportConnectionError(error) }
        } else {
            await superviseCodexCLI(session)
        }
    }

    private func restoreDormantLeadForSupervision(_ session: WorkspaceSession) async {
        // Supervision has no instruction to deliver: a sleeping Claude lead wakes on its next event.
        if !session.isClaudeSession, isProjectLeadTile(session.id), workspaceTiles.isVisible(session.id),
           restorePolicy.recoversRememberedSessions, CockpitRunningSessionMemory.isEnabled(),
           Self.permitsDormantProjectLeadReattachment(
               stopped: scopeStopped(session),
               manuallyPaused: CockpitManualGoalPauses.holds(session),
               accountBlocked: CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil,
               alreadyRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
               restorationPending: session.restoration == .pending,
               switchInFlight: CockpitRuntimeSwitchTransactions.held.contains(session.id),
           ), !CockpitRestoreInFlight.sessions.contains(session.id),
           let permit = CockpitGlobalStopPolicy.shared.workPermit() {
            let retryKey = "supervision:\(session.id.rawValue.uuidString)"
            guard CockpitProjectLeadDormantReattachment.claim(retryKey) else { return }
            await restoreRememberedSession(session, permit: permit)
            if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
                CockpitProjectLeadDormantReattachment.clear(retryKey)
            }
        }
    }

    /// Both transports must already exist. The host checks the endpoint again when it attaches;
    /// requireExistingProcess forbids a fallback if the original frontend exits in the meantime.
    func retainedProjectLeadConfiguration(
        _ session: WorkspaceSession, directory: URL,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?, permit: CockpitGlobalStopPermit,
    ) async throws -> TerminalLaunchConfiguration {
        let binding = RuntimeSwitchSourceBinding(session)
        let authorize: @MainActor @Sendable () throws -> Void = {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard stillWanted?(session) ?? true, isProjectLeadTile(session.id), !scopeStopped(session),
                  !CockpitManualGoalPauses.holds(session), workspaceTiles.isVisible(session.id),
                  CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
                  workspaceSessions.contains(where: {
                      RuntimeSwitchSourceBinding($0) == binding && Self.sameCompanionInstructionBinding(session, $0)
                  })
            else { throw CancellationError() }
        }
        try authorize()
        guard let connector = orchestrationConnector, let commands = sessionCommands,
              let threadID = session.threadID,
              let retained = try await CockpitPersistentTerminals.retainedReattachment(
                  for: session, workingDirectory: directory,
              ), retained.kind == .managedRemote,
              retained.configuration.persistence?.retainedProcess != nil,
              let connection = try await connector.existingTerminalConnection(
                  accountID: session.accountID, sessionID: session.id,
                  historyAccountID: session.effectiveHistoryAccountID,
              ), connection.preservesSessionOnDetach else { throw CancellationError() }
        _ = try await orchestrationContext(
            for: session, threadID: threadID, runtimeIdentifier: connection.runtimeIdentifier,
            permissions: session.permissions, connector: connector, commands: commands,
            authorize: authorize, existingRetainedOnly: true,
        )
        try authorize()
        try await bindNativeQuestionIfLoaded(
            for: session, threadID: threadID, connection: connection, commands: commands,
        )
        try authorize()
        rememberNativeQuestionConnection(connection, for: session)
        return TerminalLaunchConfiguration(
            executable: retained.configuration.executable, arguments: connection.arguments + ["resume", threadID],
            workingDirectory: directory,
        ).persisting(retained.configuration.persistence)
    }
}
