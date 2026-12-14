import CodexAPI
import CoreDomain
import OrchestrationFeature
import SessionFeature
import SwiftUI
import TerminalAPI

extension CockpitRootView {
    @ViewBuilder
    var orchestrationSheet: some View {
        if let orchestration {
            OrchestrationPanel(
                controller: orchestration,
                accounts: accountController.accounts.map { .init(id: $0.id, name: $0.alias) },
                quotaAccounts: accountController.accounts
                    .filter { $0.usageProvider != .deepseek }
                    .map { .init(id: $0.id, name: $0.alias) },
                sessions: workspaceSessions, modelCatalog: modelCatalogController,
                projects: projectController.listedProjects
                    + (projectController.chatContainer.map { [$0] } ?? []),
                isRunning: { runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true },
                connect: connectOrchestratedSession,
                requiresImportedReview: requiresImportedSessionReview,
                resume: resumeOrchestration,
                openSession: { id in
                    guard let session = workspaceSessions.first(where: { $0.id == id }) else { return }
                    showsOrchestration = false
                    showsOrchestrationDashboard = false
                    focus(session)
                },
                dispatchWorkPackage: { await dispatchWorkPackage($0, revision: $1) },
                workPackageDispatchStatus: workPackageDispatchStatus,
                openTerminal: openOrchestratorTerminal,
                terminal: orchestrationTerminal, terminalOwner: orchestrationTerminalOwner,
            )
        }
    }

    func resumeOrchestration() async {
        await resumeOrchestration(stillWanted: { true })
    }

    /// Only a resume somebody asked for reopens the visible tiles of the selection; every other one
    /// takes the coordinator back up over what already runs.
    nonisolated static func resumeTakesSession(
        visible: Bool, running: Bool, selected: Bool, restoreInactive: Bool,
    ) -> Bool {
        selected && (running || (restoreInactive && visible))
    }

    private func resumeSessions(
        _ selectedThreads: Set<SelectedOrchestrationThread>, restoreInactive: Bool,
    ) -> [WorkspaceSession] {
        workspaceSessions.filter { session in
            guard let threadID = session.threadID else { return false }
            return Self.resumeTakesSession(
                visible: workspaceTiles.isVisible(session.id),
                running: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                selected: selectedThreads.contains(.init(accountID: session.accountID, threadID: threadID)),
                restoreInactive: restoreInactive,
            )
        }
    }

    func resumeOrchestration(
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
        restoreInactiveSelections: Bool = true,
    ) async {
        guard stillWanted(), let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        guard requirePrimaryWindow(), let orchestration else {
            CockpitOrchestrationLog.logger.notice("resume skipped: no primary window or coordinator")
            return
        }
        let policyRevision = orchestration.state.settings.policy.version
        let selectedThreads = selectedOrchestrationThreads(in: orchestration)
        let sessions = resumeSessions(selectedThreads, restoreInactive: restoreInactiveSelections)
        guard !importedSessionNeedsReview(sessions) else { return }
        guard resumeRequestIsValid(
            policyRevision: policyRevision,
            selectedThreads: selectedThreads,
            controller: orchestration,
        ) else {
            CockpitOrchestrationLog.logger.notice("resume stopped: selection changed")
            return
        }
        // Resume before restoring terminals so slow restores cannot pause the coordinator.
        CockpitOrchestrationLog.logger.notice("resume with \(sessions.count, privacy: .public) sessions")
        guard stillWanted() else { return }
        CockpitRunningSessionMemory.isOrchestrationPausedByUser = false
        await orchestration.resume()
        if !orchestration.isPaused {
            CockpitRunningSessionMemory.recordOrchestrationRunning(false)
        }
        guard stillWanted(), CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
        for session in sessions where restoreInactiveSelections
            && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true {
            Task {
                guard stillWanted(), CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
                await restore(session, focusAfterRestore: false, stillWanted: { candidate in
                    stillWanted() && CockpitGlobalStopPolicy.shared.isCurrent(permit)
                        && Self.sameCompanionInstructionBinding(session, candidate)
                })
            }
        }
    }

    private func importedSessionNeedsReview(_ sessions: [WorkspaceSession]) -> Bool {
        guard sessions.contains(where: {
            requiresImportedSessionReview($0) && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning != true
        }) else { return false }
        CockpitOrchestrationLog.logger.notice("resume stopped: an imported session needs review")
        projectNotice = ProjectNotice(
            title: String(localized: "Lokale Session zuerst prüfen", bundle: .main),
            message: String(
                localized: """
                Öffne jede ausgewählte lokale Codex-Sitzung ausdrücklich und prüfe ihre Berechtigungen, \
                bevor du die Orchestrierung fortsetzt.
                """,
                bundle: .main,
            ),
        )
        return true
    }

    private func selectedOrchestrationThreads(
        in controller: OrchestrationController,
    ) -> Set<SelectedOrchestrationThread> {
        Set(controller.state.tasks.compactMap { task in
            guard !task.isArchived, let identity = task.responsibleSession,
                  controller.state.settings.selectedSessions.contains(identity),
                  let threadID = identity.threadID
            else { return nil }
            return SelectedOrchestrationThread(accountID: identity.accountID, threadID: threadID)
        })
    }

    private func resumeRequestIsValid(
        policyRevision: Int,
        selectedThreads: Set<SelectedOrchestrationThread>,
        controller: OrchestrationController,
    ) -> Bool {
        !Task.isCancelled && controller.state.settings.enabled
            && controller.state.settings.policy.version == policyRevision
            && selectedOrchestrationThreads(in: controller) == selectedThreads
    }

    func connectOrchestratedSession(
        _ session: WorkspaceSession,
        reviewedPermissions: SessionPermissionConfiguration? = nil,
    ) {
        guard requirePrimaryWindow() else { return }
        if session.isClaudeSession {
            Task { await superviseClaudeSession(session, selecting: true) }
            return
        }
        if let identity = orchestration?.connectedIdentity(sessionID: session.id, accountID: session.accountID),
           identity.threadID == session.threadID {
            Task { await orchestration?.reselect(identity) }
            return
        }
        guard !requiresImportedSessionReview(session) || reviewedPermissions != nil else { return }
        Task {
            do {
                try await connectManagedSession(session, reviewedPermissions: reviewedPermissions)
            } catch { orchestration?.reportConnectionError(error) }
        }
    }

    func managedRestoreLaunch(
        for session: WorkspaceSession,
        reviewedPermissions: SessionPermissionConfiguration? = nil,
        defersManagedContextRegistration: Bool = false,
        authorize: (@MainActor @Sendable () throws -> Void)? = nil,
    ) async throws -> CodexSessionLaunch? {
        if !session.isClaudeSession, isProjectLeadTile(session.id) {
            return try await managedLaunch(
                for: session, selecting: false, reviewedPermissions: reviewedPermissions, authorize: authorize,
                defersManagedContextRegistration: defersManagedContextRegistration,
            )
        }
        guard orchestration?.state.tasks.contains(where: {
            !$0.isArchived && ($0.responsibleSession?.sessionID == session.id
                || ($0.responsibleSession?.accountID == session.accountID
                    && $0.responsibleSession?.threadID == session.threadID))
                && $0.responsibleSession?.runtimeIdentifier != "unconnected"
                && $0.responsibleSession?.runtimeIdentifier.hasPrefix("codex-cli-") == false
        }) == true else { return nil }
        return try await managedLaunch(
            for: session, selecting: false, reviewedPermissions: reviewedPermissions, authorize: authorize,
            defersManagedContextRegistration: defersManagedContextRegistration,
        )
    }

    func managedLaunch(
        for session: WorkspaceSession, selecting: Bool,
        reviewedPermissions: SessionPermissionConfiguration? = nil,
        authorize: (@MainActor @Sendable () throws -> Void)? = nil,
        defersManagedContextRegistration: Bool = false,
    ) async throws -> CodexSessionLaunch {
        guard let orchestration, let orchestrationConnector, let sessionCommands, let threadID = session.threadID else {
            throw OrchestrationError.unavailable
        }
        try authorize?()
        try requireManagedSessionBinding(session, controller: orchestration)
        let connection = try await managedRestoreConnection(for: session, connector: orchestrationConnector)
        try authorize?()
        try requireManagedSessionBinding(session, controller: orchestration)
        let context = try await managedRestoreContext(
            for: session, threadID: threadID, connection: connection,
            permissions: codexLeadPermissions(session.id, requested: reviewedPermissions ?? session.permissions),
            connector: orchestrationConnector, commands: sessionCommands, authorize: authorize,
        )
        try requireManagedSessionBinding(session, controller: orchestration)
        let launch = try await sessionCommands.remoteLaunch(.init(
            session: .init(
                threadID: threadID, name: session.session, workingDirectory: context.workingDirectory,
                model: context.model?.model, instructionSources: context.instructionSources,
            ),
            accountID: session.accountID,
            configuration: .init(
                model: context.model?.model, reasoning: context.model?.reasoningEffort,
                permissions: codexLeadPermissions(session.id, requested: reviewedPermissions ?? session.permissions),
                memory: session.memory,
            ),
            arguments: connection.arguments, environment: connection.environment,
        )).withLastActivityAt(session.updatedAt)
        try authorize?()
        try requireManagedSessionBinding(session, controller: orchestration)
        try await bindNativeQuestionIfLoaded(
            for: session, threadID: threadID, connection: connection, commands: sessionCommands,
        )
        try requireManagedSessionBinding(session, controller: orchestration)
        await registerManagedRestoreContext(
            context, session: session, threadID: threadID, selecting: selecting, controller: orchestration,
            authorize: authorize, deferred: defersManagedContextRegistration,
        )
        try authorize?()
        rememberNativeQuestionConnection(connection, for: session.replacing(with: launch))
        return launch
    }

    func openOrchestratorTerminal() {
        guard let orchestration, let orchestrationConnector, let sessionCommands,
              let accountID = orchestration.state.settings.orchestratorAccountID,
              let threadID = orchestration.codexCoordinatorThreadID,
              let terminal = terminalSessionFactory?.makeSession() else { return }
        Task {
            do {
                let connection = try await coordinatorTerminalConnection(accountID: accountID, threadID: threadID)
                let model = orchestration.state.settings.modelStrategy.selection
                let launch = try await sessionCommands.remoteLaunch(.init(
                    session: .init(
                        threadID: threadID,
                        name: String(localized: "Orchestrator", bundle: .main),
                        workingDirectory: orchestrationConnector.neutralDirectory,
                        model: model?.model,
                    ),
                    accountID: accountID,
                    configuration: .init(
                        model: model?.model,
                        reasoning: model?.reasoningEffort,
                        permissions: .restrictiveFallback,
                    ),
                    arguments: connection.arguments, environment: connection.environment,
                ))
                try await installCoordinatorTerminal(
                    launch,
                    accountID: accountID,
                    threadID: threadID,
                    terminal: terminal,
                )
            } catch { orchestration.reportConnectionError(error) }
        }
    }
}

private struct SelectedOrchestrationThread: Hashable {
    let accountID: AccountID
    let threadID: String
}
