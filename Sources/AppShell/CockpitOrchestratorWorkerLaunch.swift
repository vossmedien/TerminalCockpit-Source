import CoreDomain
import Foundation
import InstructionFeature
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import RemoteSessionHostAdapter
import SessionFeature

extension CockpitRootView {
    /// The one start point of every provider (ADR 0057 point 4).
    func launchWorker(
        _ provider: WorkerProvider, project: PersistedProject, directory: String, preferring parent: WorkspaceSession?,
        model: String? = nil, reasoning: String? = nil,
        accountID: AccountID? = nil, taskClass: DelegationTaskClass? = nil, reservedSessionID: SessionID? = nil,
        placement: DelegationPlacement? = nil, requirements: RemoteTaskRequirements = .none,
        permissions plannedPermissions: SessionPermissionConfiguration? = nil, startsInPlan: Bool = false,
        spendingDelegation: String, spendingSubject: SpendingSubject = .worker,
        authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
        openCodeBrief: String? = nil, agentMode: NativeAgentMode? = nil, skipInterview: Bool = true,
    ) async throws -> SessionID {
        let tile = CockpitRemoteWorkers.launchTile(
            reservedSessionID, taskClass: taskClass, placement: placement, requirements: requirements,
        )
        defer { endWorkerLaunch(tile) }
        let setup = try await prepareWorkerSetup(
            provider: provider, project: project, preferring: parent, explicitAccount: accountID,
            requestedModel: (model, reasoning),
            spending: (taskClass, spendingDelegation, spendingSubject),
            launch: (reservedSessionID, plannedPermissions, tile, authorizeLaunch),
        )
        let resolved = CockpitSessionAgentModes.shared.resolveWorkerLaunchMode(
            agentMode: agentMode, spendingDelegation: spendingDelegation,
            startsInPlan: startsInPlan, skipInterview: skipInterview, tile: tile,
        )
        let plan = WorkerLaunchPlan(
            provider: provider, project: project, directory: directory, account: setup.account,
            explicitAccount: accountID, selection: setup.selection, permissions: setup.permissions, tile: tile,
            reservedSessionID: reservedSessionID, startsInPlan: startsInPlan || resolved.mode == .plan,
            openCodeBrief: openCodeBrief, agentMode: resolved.mode, skipInterview: resolved.skipInterview,
            auth: (setup.authorize, authorizeAsyncLaunch),
        )
        do {
            if provider == .claude {
                return try await launchClaudeSession(
                    plan.claudeChoice, directory: URL(fileURLWithPath: directory), project: project, focuses: false,
                    reservedSessionID: tile, authorizeLaunch: setup.authorize,
                    authorizeAsyncLaunch: authorizeAsyncLaunch,
                )
            }
            return try await dispatchWorkerLaunch(plan)
        } catch {
            if !workspaceSessions.contains(where: { $0.id == tile }) {
                CockpitSessionAgentModes.shared.set(resolved.previousMode, for: tile)
            }
            throw error
        }
    }

    private func prepareWorkerSetup(
        provider: WorkerProvider, project: PersistedProject, preferring parent: WorkspaceSession?,
        explicitAccount: AccountID?, requestedModel: (model: String?, reasoning: String?),
        spending: (taskClass: DelegationTaskClass?, delegation: String, subject: SpendingSubject),
        launch: (
            reservedSessionID: SessionID?,
            permissions: SessionPermissionConfiguration?,
            tile: SessionID,
            authorize: (@MainActor () throws -> Void)?,
        ),
    ) async throws -> (
        account: AccountID, permissions: SessionPermissionConfiguration,
        authorize: @MainActor () throws -> Void, selection: SessionModelSelection,
    ) {
        let account = try beginAutomaticWorkerLaunch(
            provider, preferring: parent, explicit: explicitAccount, projectID: project.id,
            tile: launch.tile, delegation: spending.delegation,
        )
        let (permissions, authorize) = workerPermissionsAndCheck(
            launch.permissions, projectID: project.id, account: account, tile: launch.tile,
            reservedSessionID: launch.reservedSessionID, authorizeLaunch: launch.authorize,
        )
        let selection = try await workerLaunchSelection(
            provider, account: account, project: project, model: requestedModel.model,
            reasoning: requestedModel.reasoning,
        )
        try await requireWorkerSpending(
            provider, selection: selection, taskClass: spending.taskClass, account: account,
            project: project, delegation: spending.delegation, subject: spending.subject,
        )
        return (account, permissions, authorize, selection)
    }

    private struct WorkerLaunchPlan {
        let provider: WorkerProvider
        let project: PersistedProject
        let directory: String
        let account: AccountID
        let explicitAccount: AccountID?
        let selection: SessionModelSelection
        let permissions: SessionPermissionConfiguration
        let tile: SessionID
        let reservedSessionID: SessionID?
        let startsInPlan: Bool
        let openCodeBrief: String?
        let agentMode: NativeAgentMode
        let skipInterview: Bool
        let auth: (@MainActor () throws -> Void, (@MainActor @Sendable () async throws -> Void)?)

        var claudeChoice: ClaudeSessionChoice {
            ClaudeSessionChoice(
                accountID: account, model: selection.model, effort: selection.reasoningEffort,
                permissions: permissions, workingDirectory: directory, startsInPlan: startsInPlan, isWorker: true,
            )
        }
    }

    private func dispatchWorkerLaunch(_ plan: WorkerLaunchPlan) async throws -> SessionID {
        switch plan.provider {
        case .opencode:
            return try await launchOpenCodeWorker(
                project: plan.project, directory: plan.directory, model: plan.selection.model,
                account: plan.explicitAccount, permissions: plan.permissions, reservedSessionID: plan.tile,
                start: (plan.openCodeBrief, plan.startsInPlan, plan.auth.0, plan.auth.1),
            )
        case .claude:
            preconditionFailure("Claude worker launch is handled in launchWorker")
        case .antigravity:
            // Antigravity (`agy`) workers launch locally; remote hosts wait until `agy` is installed there (TC#297).
            let choice = AntigravityModeSessionChoice(
                accountID: plan.account, model: plan.selection.model, effort: plan.selection.reasoningEffort,
                permissions: plan.permissions, workingDirectory: plan.directory,
                agentMode: plan.agentMode, skipInterview: plan.skipInterview,
            )
            return try await launchPlannedAntigravityMode(
                choice, project: plan.project, tile: plan.tile, initialPrompt: plan.openCodeBrief, auth: plan.auth,
            )
        case .codex, .deepseek:
            plan.reservedSessionID.map(CockpitWorkerStartAttempts.mayStart)
            if plan.startsInPlan {
                CockpitPlanStart.pendingCodexPlans.insert(plan.tile)
            }
            return try await launchPlannedCodex(
                project: plan.project, directory: plan.directory, account: plan.account, selection: plan.selection,
                permissions: plan.permissions, tile: plan.tile, authorize: plan.auth.0,
                authorizeAsyncLaunch: plan.auth.1,
            )
        }
    }

    private func beginAutomaticWorkerLaunch(
        _ provider: WorkerProvider, preferring parent: WorkspaceSession?, explicit accountID: AccountID?,
        projectID: ProjectID, tile: SessionID, delegation: String,
    ) throws -> AccountID {
        let account = try selectedWorkerAccount(
            provider, preferring: parent, explicit: accountID, projectID: projectID, excluding: tile,
        )
        try requireAutomaticAccountWork(account, excluding: tile)
        CockpitWorkerPlans.launch(delegation, tile: tile, on: account)
        return account
    }

    private func endWorkerLaunch(_ tile: SessionID) {
        CockpitAccountWorkReserve.shared.automaticStarts[tile] = nil
        CockpitRemoteWorkers.forgetLaunch(tile)
    }

    private func requireWorkerSpending(
        _ provider: WorkerProvider, selection: SessionModelSelection, taskClass: DelegationTaskClass?,
        account: AccountID, project: PersistedProject, delegation: String, subject: SpendingSubject,
    ) async throws {
        try await requireSpendingAllowed(
            provider: provider.rawValue, model: selection.model, effort: selection.reasoningEffort,
            taskClass: taskClass, account: account, project: project, delegation: delegation,
            stage: .effect, subject: subject,
        )
    }

    /// The permissions and the launch check of a worker start, resolved once.
    private func workerPermissionsAndCheck(
        _ planned: SessionPermissionConfiguration?, projectID: ProjectID, account: AccountID, tile: SessionID,
        reservedSessionID: SessionID?, authorizeLaunch: (@MainActor () throws -> Void)?,
    ) -> (SessionPermissionConfiguration, @MainActor () throws -> Void) {
        let permissions = planned ?? orchestratorWorkerPermissions(for: projectID)
        return (
            permissions,
            automaticWorkerLaunchCheck(
                account, tile: tile,
                base: workerLaunchCheck(permissions, projectID, reservedSessionID, authorizeLaunch),
            ),
        )
    }

    /// The Codex branch of a planned worker start. Its native app server and thread start before the
    /// TUI, so the whole start may have run before the tile appears.
    private func launchPlannedCodex(
        project: PersistedProject, directory: String, account: AccountID, selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration, tile: SessionID,
        authorize: @escaping @MainActor () throws -> Void,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws -> SessionID {
        let draft = projectSessionDraft(for: project).retargeted(to: project, workingDirectory: directory)
        return try await launchCodexSession(
            in: draft, workingDirectory: directory, accountID: account, selection: selection,
            permissions: permissions, memory: .disabled, focuses: false, reservedSessionID: tile,
            isWorker: true, authorizeLaunch: authorize, authorizeAsyncLaunch: authorizeAsyncLaunch,
        )
    }

    /// The model and effort this start really uses, resolved once for the check and the launch.
    private func workerLaunchSelection(
        _ provider: WorkerProvider, account: AccountID, project: PersistedProject,
        model: String?, reasoning: String?,
    ) async throws -> SessionModelSelection {
        try WorkerModelCompatibility.require(provider: provider, model: model)
        if provider == .opencode {
            let chosen = try model ?? openCodeWorkerSelection(
                model: nil, taskClass: nil, planFirst: false, project: project, account: account,
            ).model
            return .init(model: chosen, reasoningEffort: OpenCodeSessionSupport.effort)
        }
        if provider == .claude {
            return .init(model: model ?? ClaudeModelCatalog.defaultModel, reasoningEffort: reasoning ?? "medium")
        }
        if let model {
            return .init(model: model, reasoningEffort: reasoning ?? "medium")
        }
        return await workerModel(for: account, project: project, provider: provider)
    }

    private func automaticWorkerLaunchCheck(
        _ account: AccountID, tile: SessionID, base: @escaping @MainActor () throws -> Void,
    ) -> @MainActor () throws -> Void {
        {
            try base()
            try requireAutomaticAccountWork(account, excluding: tile)
        }
    }

    func orchestratorWorkerPermissions(
        for projectID: ProjectID, sessionID _: SessionID? = nil, provider _: WorkerProvider? = nil,
    ) -> SessionPermissionConfiguration {
        Self.resolvedWorkerPermissions(
            coordinator: orchestration?.state.settings.coordinatorPermissions,
            projectDefault: projectDefaultPermissions(for: projectID),
        )
    }

    static func resolvedWorkerPermissions(
        coordinator: SessionPermissionConfiguration?, projectDefault: SessionPermissionConfiguration,
    ) -> SessionPermissionConfiguration {
        coordinator ?? projectDefault
    }

    static func requireWorkerPermissions(
        _ expected: SessionPermissionConfiguration, current: SessionPermissionConfiguration,
    ) throws {
        guard expected == current else {
            let detail = "\(String(describing: expected)) != \(String(describing: current))"
            CockpitOrchestrationLog.logger.error("worker launch permissions \(detail, privacy: .public)")
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
    }
}
