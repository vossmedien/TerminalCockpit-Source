import CoreDomain
import Foundation
import InstructionFeature
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import SessionFeature

extension CockpitRootView {
    func workerLaunchPlan(
        _ action: OrchestratorAction, project: PersistedProject, parent: WorkspaceSession?, provider: WorkerProvider,
        accountID: AccountID, directory: String, intentID: String, branch: String?,
    ) async throws -> NativeInstructionLaunchPlan {
        let selection: SessionModelSelection = if provider == .opencode {
            // Every start path plans here: the free-model class, plan-first and customer rules apply to all.
            try openCodeWorkerSelection(
                model: action.model, taskClass: action.taskClass, planFirst: action.planFirst, project: project,
                account: accountID,
            )
        } else if provider == .claude {
            .init(model: action.model ?? ClaudeModelCatalog.defaultModel, reasoningEffort: action.reasoning ?? "medium")
        } else if let model = action.model {
            .init(model: model, reasoningEffort: action.reasoning ?? "medium")
        } else {
            await workerModel(for: accountID, project: project, provider: provider)
        }
        try WorkerModelCompatibility.require(provider: provider, model: selection.model)
        let goal = effectiveWorkerGoal(action)
        let actionMode = action.agentMode.flatMap(NativeAgentMode.init(rawValue:))
        let agentMode = actionMode ?? action.contract?.agentMode ?? (action.planFirst == true ? .plan : .standard)
        return try .init(
            handoffID: intentID, contractDigest: Self.workerContractDigest(action), workingDirectory: directory,
            providerIdentifier: provider.rawValue, model: selection.model,
            reasoningEffort: action.reasoning ?? selection.reasoningEffort,
            permissions: orchestratorWorkerPermissions(for: project.id), parentSessionID: parent?.id,
            parentAccountID: parent?.accountID, parentThreadID: parent?.threadID,
            requestedGoalDigest: goal.map { Self.nativeInstructionPayloadDigest(
                payloadIdentity: "worker-goal/v1",
                text: $0,
            ) },
            decisionID: action.decisionID,
            branch: branch,
            planApproval: (action.planFirst == true || agentMode == .plan)
                ? (action.planIsRoutine ? .routine : .user) : nil,
            ownedFiles: action.contract?.ownedFiles, taskClass: action.taskClass, placement: action.placement,
            agentMode: agentMode == .standard ? nil : agentMode,
        )
    }

    func plannedWorkerBody(
        _ action: OrchestratorAction, parent: WorkspaceSession?, plan: NativeInstructionLaunchPlan,
        delegation: String, branch: String?,
    ) async -> String {
        let brief = await workerBrief(
            action, parent: parent, delegation: delegation, directory: plan.workingDirectory, branch: branch,
        )
        // Claude drives its own `/goal`; OpenCode's goal exists through the goal plugin, which the
        // start path commands directly (K3). Both get no `create_goal` instruction in the brief: one
        // instruction per goal, never a second one beside the command (review 8, blocker 3).
        let body = Self.workerBody(
            brief, goal: effectiveWorkerGoal(action), providerIdentifier: plan.providerIdentifier,
        )
        let actionMode = action.agentMode.flatMap(NativeAgentMode.init(rawValue:))
        let agentMode = plan.agentMode ?? actionMode ?? action.contract?.agentMode
            ?? (plan.planApproval != nil ? .plan : .standard)
        guard plan.providerIdentifier == WorkerProvider.antigravity.rawValue, agentMode != .standard else {
            return body
        }
        return RuntimeProviderDescriptor.nativeModePrompt(
            body, mode: agentMode, provider: .antigravity, skipInterview: action.skipInterview ?? true,
        )
    }

    func effectiveWorkerGoal(_ action: OrchestratorAction) -> String? {
        normalizedWorkerGoal(action.goal) ?? normalizedWorkerGoal(action.task)
            ?? normalizedWorkerGoal(action.workDraft?.taskInstruction)
    }

    func normalizedWorkerGoal(_ goal: String?) -> String? {
        let value = goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    func prepareWorkerInput(
        _ action: OrchestratorAction, tile: SessionID, provider: WorkerProvider, parent: WorkspaceSession?,
        delegation: String, directory: String, branch: String?, deferred: Bool,
    ) async {
        guard !deferred else { return }
        let brief = await workerBrief(
            action, parent: parent, delegation: delegation, directory: directory, branch: branch,
        )
        queueFirstInput(
            brief, goal: action.goal, for: tile, provider: provider,
        )
    }

    func workerBrief(
        _ action: OrchestratorAction, parent: WorkspaceSession?, delegation: String, directory: String,
        branch: String?,
    ) async -> String {
        var busyFiles: [String] = []
        if let parent, let changes = await GitParallelWork.changes(
            in: URL(fileURLWithPath: parent.path), executor: CockpitGitWorkspace.executor,
        ) {
            busyFiles = changes.files.sorted()
        }
        let pack = await WorkerContextPack.buildWithADRHints(
            contextFiles: action.contract?.contextFiles ?? [], ownedFiles: action.contract?.ownedFiles ?? [],
            directory: directory,
        )
        let context = await Self.escalationContext(delegation).map { [$0, pack].compactMap(\.self)
            .joined(separator: "\n\n")
        } ?? pack
        return WorkerBrief.render(
            // Without a parent the report goes into the orchestrator's chat (CockpitOrchestratorWorkers).
            task: action.task ?? action.goal ?? "", delegationID: delegation,
            parentTitle: parent.map { "\($0.project) · \($0.session)" }, directory: directory, branch: branch,
            busyFiles: busyFiles, contract: action.contract, keepsTaskList: SessionChecklistSetting.isOn,
            asChat: parent == nil && projectController.chatContainer.map {
                directory.hasPrefix($0.canonicalPath + "/")
            } == true,
            readOnly: action.workDraft != nil && action.worktree == false,
            context: Self.withPredecessorInterfaces(context, of: delegation),
            placement: CockpitWorkerPlacements.briefLines(delegation),
        )
    }

    /// Claude retains its own goal driver. Codex creates its native goal from one initial message;
    /// a later `/goal` command would race with the agent's creation and ask to replace that goal.
    func queueFirstInput(_ brief: String, goal: String?, for tile: SessionID, provider: WorkerProvider) {
        if provider == .claude {
            CockpitClaudeFirstMessages.set(brief, for: tile)
            CockpitClaudeGoals.set(goal, for: tile)
            return
        }
        let text = provider == .opencode || provider == .antigravity ? Self.goalFreeFirstMessage(brief, goal: goal)
            : Self.workerFirstMessage(brief, goal: goal)
        CockpitWorkerLinks.shared.queue(text, for: tile, sender: .orchestrator)
    }

    /// The one brief body rule: providers whose goal the start path commands itself never get a second
    /// `create_goal` instruction in the brief.
    static func workerBody(_ brief: String, goal: String?, providerIdentifier: String) -> String {
        if [WorkerProvider.claude.rawValue, WorkerProvider.opencode.rawValue, WorkerProvider.antigravity.rawValue]
            .contains(providerIdentifier) {
            return goalFreeFirstMessage(brief, goal: goal)
        }
        return workerFirstMessage(brief, goal: goal)
    }

    static func goalFreeFirstMessage(_ brief: String, goal: String?) -> String {
        brief + (goal.map { "\n\nZiel dieser neuen Sitzung:\n" + $0 } ?? "")
    }

    static func workerFirstMessage(_ brief: String, goal: String?) -> String {
        guard let goal = goal?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty else { return brief }
        return brief + "\n\nNatives Goal für diese neue Sitzung:\n" + goal + "\n\n"
            + "Prüfe zuerst das vorhandene native Goal. Falls noch keines existiert, lege genau einmal "
            + "mit create_goal dieses eigene Goal an. Ein vorhandenes Goal samt Identität und Verbrauch "
            + "bleibt unverändert; nicht ersetzen oder für diesen Auftrag umwidmen. Melde eine abweichende "
            + "bestehende Zielsetzung als Konflikt. Das Prüfbudget steht im Auftrag und ist kein neues Ziel."
    }

    /// Match by stable ID/path or unique name; never select an arbitrary checkout.
    static func resolveProject(
        _ name: String?, in projects: [PersistedProject], preferred: ProjectID? = nil,
    ) -> PersistedProject? {
        let text = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !text.isEmpty else { return projects.first { $0.id == preferred } }
        if let exact = projects.first(where: {
            $0.id.rawValue.uuidString.lowercased() == text || $0.canonicalPath.lowercased() == text
        }) {
            return exact
        }
        let exactNames = projects.filter { $0.name.lowercased() == text }
        let matches = exactNames.isEmpty ? projects.filter { $0.name.lowercased().contains(text) } : exactNames
        return matches.first { $0.id == preferred } ?? (matches.count == 1 ? matches.first : nil)
    }

    /// `minimum` (a task class's admission minimum) applies to the automatic choice only, not a named account.
    func selectedWorkerAccount(
        _ provider: WorkerProvider, preferring parent: WorkspaceSession?, explicit accountID: AccountID?,
        projectID: ProjectID? = nil, excluding sessionID: SessionID? = nil, minimum: Int? = nil,
        delegation: String? = nil,
    ) throws -> AccountID {
        if provider == .opencode {
            return try openCodeWorkerAccount(explicit: accountID, excluding: sessionID, delegation: delegation)
        }
        guard let accountID else {
            let selected = try workerAccount(
                provider, preferring: parent, projectID: projectID, excluding: sessionID, minimum: minimum,
            )
            try requireAutomaticAccountWork(selected, excluding: sessionID)
            return selected
        }
        if provider == .claude {
            guard ClaudeAccountsController.shared.account(accountID) != nil else {
                throw OrchestratorActionError.providerUnavailable(provider.title)
            }
        } else if provider == .antigravity {
            guard AntigravityAccountsController.shared.account(accountID) != nil else {
                throw OrchestratorActionError.providerUnavailable(provider.title)
            }
        } else {
            guard let account = accountController.accounts.first(where: { $0.id == accountID }),
                  (account.usageProvider == .deepseek) == (provider == .deepseek),
                  account.status.permitsSessionCreation else {
                throw OrchestratorActionError.providerUnavailable(provider.title)
            }
        }
        try requireAutomaticAccountWork(accountID, excluding: sessionID)
        return accountID
    }

    func workerExecutionAccount(
        _ action: OrchestratorAction, provider: WorkerProvider, parent: WorkspaceSession?, explicit: AccountID?,
        planning: Bool = false,
    ) throws -> AccountID {
        let requested = try action.account.map { try workerAccountReference($0, provider: provider) }
        if let explicit, let requested,
           explicit != requested {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        let parent = parent ?? action.link.flatMap { resolveSession($0, origin: nil) }
        let projectID = action.project.flatMap {
            Self.resolveDelegationProject($0, in: projectController.listedProjects)?.id
        } ?? parent?.projectID
        return try selectedWorkerAccount(
            provider, preferring: parent, explicit: explicit ?? requested, projectID: projectID,
            minimum: classAdmissionMinimum(action.taskClass), delegation: planning ? action.handoffID : nil,
        )
    }
}
