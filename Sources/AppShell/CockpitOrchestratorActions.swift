import AutomationDomain
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import SessionFeature

extension CockpitRootView {
    func installOrchestratorActions() {
        configureAutonomousWorkerHandoffs()
        configureNativeInstructionAuthorization(namespace: "worker-handoff") { await authorizeWorkerHandoff($0) }
        configureNativeInstructionAuthorization(namespace: CockpitCompanionQueuedInstructions.workerScope) {
            await authorizeWorkerHandoff($0)
        }
        orchestration?.claudeMigrationHandler = { beginRequestedClaudeMigration(instruction: $0) }
        orchestration?.guardsPublishingStrictly = { isChatSession($0) }
        orchestration?.chatFolder = { chatFolder(of: $0) }
        orchestration?.mailReadHandler = { try await readMailForCoordinator($0) }
        orchestration?.deliveryPreparation = { decision, context, authorize, check in
            try await prepareAutoParkAction(decision, context: context, authorize: authorize, check: check)
        }
        orchestration?.actionHandler = { actions, origin, request in
            await performOrchestratorActions(actions, origin: origin, request: request)
        }
        orchestration?.requestActionHandler = { actions, request, requestID in
            await performOrchestratorActions(actions, origin: nil, request: request, requestID: requestID)
        }
    }

    /// Carries out what the coordinator decided, through the same paths the user has.
    /// `userDirected`: the user asked for it in a session's input (`@o …`, its text `request`); like
    /// the direct chat it may steer, while `origin` still names the session "diese" refers to.
    @discardableResult
    func performOrchestratorActions(
        _ actions: [OrchestratorAction],
        origin: SessionID?,
        userDirected: Bool = false,
        request: String? = nil,
        requestID: UUID? = nil,
        scheduledRun: ScheduledRun? = nil,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async -> OrchestratorActionReceipt {
        if let refusal = CockpitScheduledOrchestratorExecution.refusal(
            actions, run: scheduledRun, hasGrant: authorize != nil,
        ) {
            return refusal
        }
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else {
            return .init(text: "Alle Aktionen sind gestoppt; nichts ausgeführt.", failed: true)
        }
        var receipts: [String] = []
        var failed = false
        var nativeInstructions: [NativeInstructionReceipt] = []
        var context = ActionContext(origin: origin, userDirected: userDirected, request: request, requestID: requestID)
        context.scheduledRun = scheduledRun
        context.authorizeEffect = authorize
        for (index, original) in actions.enumerated() {
            context.actionIndex = index
            let action = boundOrchestratorAction(original, context: context)
            do {
                try Task.checkCancellation()
                try await authorize?()
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try await receipts.append(performOrchestratorAction(action, context: &context, permit: permit))
            } catch {
                failed = true
                receipts.append("\(action.kind.rawValue): \(error.localizedDescription)")
                CockpitOrchestrationLog.logger.error("coordinator action failed: \(error, privacy: .public)")
                // Later session actions must never fall back to another project after failed creation.
                if action.kind == .createProject {
                    break
                }
            }
            if let id = action.handoffID,
               let record = try? await NativeInstructionJournal.shared.lookup("worker-handoff:" + id) {
                nativeInstructions.append(record.receipt)
                receipts.append(Self.workerHandoffStatus(record.receipt))
            }
        }
        return .init(
            text: receipts.isEmpty ? "Keine ausführbare Aktion." : receipts.joined(separator: "\n"),
            failed: failed, nativeInstructions: nativeInstructions + context.nativeInstructions,
        )
    }

    private func boundOrchestratorAction(_ original: OrchestratorAction, context: ActionContext) -> OrchestratorAction {
        var action = original
        if let run = context.scheduledRun, action.kind == .startSession || action.kind == .startChat {
            action.handoffID = ScheduledOrchestratorInstruction.intentID(for: run, index: context.actionIndex)
        }
        if let run = context.scheduledRun, action.kind == .resumeGoal {
            action.handoffID = ScheduledOrchestratorInstruction.resumeRequestID(for: run, index: context.actionIndex)
                .uuidString
        }
        if action.kind == .startSession, action.handoffID == nil {
            action.handoffID = action.workDraft.map(\.workPackageID.rawValue.uuidString)
        }
        return action
    }

    private func performOrchestratorAction(
        _ action: OrchestratorAction,
        context: inout ActionContext,
        permit: CockpitGlobalStopPermit,
    ) async throws -> String {
        let (origin, userDirected) = (context.origin, context.userDirected)
        switch action.kind {
        case .switchRuntime, .switchAccount, .switchModel, .resumeGoal, .reopenSession, .pauseSession,
             .setAccountReserve,
             .setFallbackGroup:
            return try await performNativeControl(
                action, origin: userDirected ? nil : origin, asking: origin, context: context,
            )
        case .closeTile:
            return try await closeTileForCoordinator(action, origin: origin, userDirected: userDirected)
        case .endGoal:
            return try await endGoalForCoordinator(action, origin: origin, userDirected: userDirected)
        case .migrateClaude:
            guard origin == nil else { throw NativeControlError("Kontextübernahme nur im direkten Nutzerchat.") }
            beginRequestedClaudeMigration(reference: action.session)
            return "Kontextübernahme angefordert; Abschluss wird gesondert bestätigt."
        case .createProject, .projectTask, .startSession, .startChat:
            return try await performProjectOrChatAction(action, context: &context, permit: permit)
        case .setJev, .readMail:
            return try performLocalOrchestratorSetting(action, context: context)
        case .setGoal, .sendMessage:
            // A session's own "@o" or the automatic loop types into tiles only with the steering
            // release; the user's direct chat and their typed mention may always.
            guard userDirected || origin == nil || orchestration?.state.settings.mode == .steer else {
                throw NativeControlError("Eingaben in Sessions nur mit Steuerfreigabe.")
            }
            try refuseOutwardStepIntoChat(action, origin: origin, userDirected: userDirected)
            return try await typeIntoSession(action, context: &context)
        }
    }

    /// Starts a session for the coordinator, optionally in its own worktree and as worker of
    /// another session, and queues its brief and goal. `routing`: the coordinator's own start, whose
    /// project the user's words must name unless it works for a session (ADR 0027).
    func startWorker(
        _ action: OrchestratorAction, origin: SessionID?, delegationID: String? = nil, routing: ActionContext? = nil,
        defersInitialInput: Bool = false,
        executionAccountID: AccountID? = nil,
        launchPermit: CockpitGlobalStopPermit? = nil,
        execution: CockpitCompanionExecution? = nil,
        autonomous: CockpitAutonomousWorkerOperation? = nil,
    ) async throws -> SessionID {
        try requireWorkerStartSources(execution, autonomous: autonomous)
        guard (execution == nil && autonomous == nil) || !defersInitialInput
        else { throw OrchestrationError.permissionChanged }
        let permit = try launchPermit ?? CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        let parent = try action.link.map { try requireOriginalParent($0, origin: origin) }
        // A linked helper of a chat, with no project named, works in that chat's folder (ADR 0026).
        let chatHome = chatHome(for: action, linkedTo: parent)
        let project = try workerProject(action, parent: parent, origin: origin, inChat: chatHome != nil)
        try CockpitScopeStopLatch.shared.requireAllowed(session: parent?.id, project: project.id)
        try CockpitScheduledOrchestratorExecution.requireProject(project.id, run: routing?.scheduledRun)
        try Self.requireMatchingParentProject(parent, project: project)
        if let routing, parent == nil, project.id != projectController.chatContainer?.id {
            try requireRouting(toProject: project, context: routing)
        }
        let provider = try WorkerProvider.requested(action.provider)
        let account = try unstoppedWorkerAccount(
            action, provider: provider, parent: parent, project: project, explicit: executionAccountID,
        )
        let delegation = try await admitWorkerStart(action, id: delegationID, project: project, account: account)
        let base = chatHome?.path ?? workerBase(parent: parent, project: project)
        // A Claude API account the delegation named explicitly may start this worker (27.10.2026).
        let named = ClaudeAPISessionSupport.takeExplicitStart(delegation: delegation, account: account)
        let inChat = chatHome != nil
        return try await ClaudeAPISessionSupport.$authorizedStart.withValue(named) {
            if !defersInitialInput {
                return try await startWorkerHandoff(
                    action, parent: parent, project: project, provider: provider, accountID: account,
                    delegation: delegation, base: base, inChat: inChat,
                    launchPermit: permit, execution: execution, autonomous: autonomous,
                    scheduledRun: routing?.scheduledRun, authorizeEffect: routing?.authorizeEffect,
                )
            }
            return try await startDeferredWorker(
                action, parent: parent, project: project, provider: provider, accountID: account,
                delegation: delegation, base: base, inChat: inChat, visible: origin == nil,
                launchPermit: permit,
            )
        }
    }

    private func workerBase(parent: WorkspaceSession?, project: PersistedProject) -> String {
        parent.map(\.path).flatMap { $0.hasPrefix(project.canonicalPath) ? $0 : nil }
            ?? parent.flatMap { CockpitWorktrees.projectID(containing: $0.path) == project.id ? $0.path : nil }
            ?? project.canonicalPath
    }

    /// Checks the provider first: without a usable account each attempt left an empty worktree.
    func workerDirectory(
        _ action: OrchestratorAction, provider: WorkerProvider, parent: WorkspaceSession?,
        project: PersistedProject, base: String, delegation: String, inChat: Bool,
        executionAccountID: AccountID? = nil,
        authorizeGitLaunch: (@Sendable () throws -> Void)? = nil,
        authorizeAsyncGitLaunch: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> (directory: String, branch: String?) {
        _ = try workerExecutionAccount(action, provider: provider, parent: parent, explicit: executionAccountID)
        if inChat {
            // In a chat's folder: a linked helper needs its contract; there is no git to check overlaps in.
            if parent != nil {
                _ = try WorkerAdmission.completeContract(action.contract)
            }
            return (base, nil)
        }
        guard try admitWorker(action, parent: parent, project: project, delegation: delegation) else {
            return (base, nil)
        }
        // #104: predecessor's worktree, main checkout or a new worktree from the default branch.
        let placed = await placedDelegatedWorker(action, parent: parent, project: project, base: base, id: delegation)
        if let existing = placed?.existing {
            WorktreeAllowlist.write(
                for: action.contract, delegationID: delegation, in: URL(fileURLWithPath: existing.directory),
            )
            return existing
        }
        let name = "\(action.role ?? provider.rawValue)-\(delegation)"
        let created = try await GitWorktrees.createWithBranch(
            in: URL(fileURLWithPath: base), name: name, executor: CockpitGitWorkspace.executor,
            authorizeLaunch: authorizeGitLaunch,
            authorizeAsyncLaunch: authorizeAsyncGitLaunch, startPoint: placed?.base?.startPoint,
        )
        WorktreeAllowlist.write(for: action.contract, delegationID: delegation, in: created.directory)
        CockpitWorktrees.remember(created.directory.path, projectID: project.id)
        return (created.directory.path, created.branch)
    }

    func noteStarted(
        _ role: String, provider: WorkerProvider, project: PersistedProject, visible: Bool,
        delegation: String, directory: String,
    ) async {
        CockpitOrchestrationLog.logger
            .notice("delegation \(delegation, privacy: .public) worker started in \(directory)")
        await orchestration?.noteInChat(String(
            localized: "Session „\(role)“ mit \(provider.title) in \(project.name) gestartet.", bundle: .main,
        ), visible: visible)
    }

    /// A linked worker needs a complete contract. With another worker of the project still
    /// running it gets its own worktree, and an `owned_files` overlap waits instead of being
    /// refused unless `allowOverlap` overrides it (empty claims and reserved placeholders still refuse).
    /// Its own claim does not count: rechecking the same delegation must not wait on itself.
    private func admitWorker(
        _ action: OrchestratorAction, parent: WorkspaceSession?, project: PersistedProject, delegation: String,
    ) throws -> Bool {
        let requested = action.worktree ?? (parent != nil)
        guard parent != nil else {
            try admitExternalWriter(action, project: project, delegation: delegation)
            return requested
        }
        let contract = try WorkerAdmission.completeContract(action.contract)
        let running = Self.writers(liveWriterClaims(in: project.id), excluding: delegation, parent: parent?.id)
        let inWorktree = requested || !running.isEmpty
        try checkWriterOverlap(
            ownedFiles: contract.ownedFiles, inWorktree: inWorktree, running: running,
            allowOverlap: action.allowOverlap, project: project.id,
        )
        return inWorktree
    }

    /// Claims other than the delegation's own, bare or as its launch intent. Only a claim of the same
    /// parent is its own; a reserved placeholder and a claim without a proven parent always block.
    static func writers(
        _ running: [WorkerAdmission.Running], excluding delegation: String, parent: SessionID?,
    ) -> [WorkerAdmission.Running] {
        running.filter { claim in
            guard !claim.reserved, let parent, claim.parent == parent else { return true }
            return claim.delegationID != delegation && claim.delegationID != "worker-handoff:" + delegation
        }
    }

    /// The refusal names the owner: its session, claim, project and claimed files beside the intersection.
    func overlapRejection(
        _ claimID: String, _ shared: [String], writers: [WorkerAdmission.Running], project: ProjectID,
    ) -> OrchestratorActionError {
        let name = projectController.projects.first { $0.id == project }?.name ?? project.rawValue.uuidString
        return Self.overlapRejection(claimID, shared, writers: writers, project: name) { id in
            CockpitWorkerLinks.shared.worker(for: id)
                ?? NativeInstructionJournal.shared.records[id]?.receipt.target.sessionID
        }
    }

    static func overlapRejection(
        _ claimID: String, _ shared: [String], writers: [WorkerAdmission.Running], project: String,
        session: (String) -> SessionID?,
    ) -> OrchestratorActionError {
        let owner = session(claimID).map { String($0.rawValue.uuidString.prefix(6)).uppercased() }
        let ownerFiles = writers.first { $0.delegationID == claimID }?.ownedFiles ?? []
        return .overlappingWorker(WriterOverlap(
            claimID: claimID, ownerSession: owner, project: project, ownerFiles: ownerFiles, shared: shared,
        ))
    }
}
