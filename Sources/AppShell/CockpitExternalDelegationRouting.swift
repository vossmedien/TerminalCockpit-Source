import AntigravityAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitRootView {
    func launchApprovedExternalDelegation(
        request: DelegationRequest, agent: String, project: PersistedProject, action initialAction: OrchestratorAction,
        receipt initialReceipt: ExternalDelegationReceipt, inbox: DelegationInbox,
    ) async throws {
        var action = initialAction
        var receipt = initialReceipt
        let projectBinding = try projectAccountBinding(for: project.id)
        try await bindExternalDelegationAccount(
            &action,
            request: Self.externalBindingRequest(request),
            project: project,
        )
        guard delegationStillNeedsPlanning(request.id, in: inbox) else { return }
        // Planning check for the external way: same rule, before the approved start is retained. The
        // saving mode routes to its profile, so an approved start carries the profile's model.
        let strictBinding = CockpitProjectAccountBinding.hasStrictProviderOrAccount(
            request, projectBinding: projectBinding,
        )
        action = spendingAdjusted(
            action, delegation: request.id, projectID: project.id.rawValue.uuidString.lowercased(),
            strictBinding: strictBinding,
        )
        try await requireSpendingAllowed(action, project: project, delegation: request.id)
        // The content is on disk before the receipt says approved: this task ends with the app.
        try inbox.retainApprovedStart(CockpitApprovedStart(
            action: action, request: request,
            explicitAccount: ClaudeAPISessionSupport.explicitAccount(delegation: request.id),
        ), id: request.id)
        CockpitApprovedStarts.inFlight.insert(request.id)
        receipt.state = .approved
        receipt.projectID = project.id.rawValue.uuidString
        receipt.provider = action.provider
        receipt.waitingFor = nil
        Self.saveExternalReceipt(&receipt, in: inbox)
        let (started, bound) = (receipt, action)
        Task {
            defer { CockpitApprovedStarts.inFlight.remove(request.id) }
            await startExternalWorker(bound, receipt: started, inbox: inbox, request: request, project: project)
        }
        await orchestration?.noteInChat(String(
            localized: "**Externer Auftrag (YOLO)** · \(agent) → \(project.name): \(request.task)", bundle: .main,
        ))
    }

    /// The requester's goal and named account bind the worker. A named account is the requester's
    /// explicit wish: the worker starts on exactly it, with the provider asked for, while it can take
    /// new work; an exhausted or reserve-held one gives way to the automatic choice of that provider
    /// (`withAvailableRequestedAccount`, user decision 25.10.2026).
    func bindDelegationAccount(
        _ action: inout OrchestratorAction, request: DelegationRequest, parent: WorkspaceSession?,
        projectBinding: CockpitProjectAccountBinding.Resolved? = nil,
    ) async throws {
        let named = request.account
        let request = withAvailableRequestedAccount(request, projectBinding: projectBinding?.accountID)
        if named != nil, request.account == nil {
            action.account = nil
            action.provider = request.provider ?? action.provider
        }
        Self.applyDelegationMode(&action, request: request)
        if let account = request.account {
            action.account = account
            action.provider = request.provider ?? accountProvider(account) ?? action.provider
        } else if action.provider == nil {
            throw WorkerUnavailable(reason: String(
                localized: "Der Delegationsplan nennt keinen Anbieter; nichts wurde gestartet.", bundle: .main,
            ))
        }
        let account: AccountID
        do {
            account = try workerExecutionAccount(
                action, provider: WorkerProvider.requested(action.provider), parent: parent, explicit: nil,
            )
        } catch where projectBinding != nil && DelegationProviderFallback.isProviderRefusal(error) {
            if let projectBinding {
                throw CockpitProjectAccountBinding.unavailableError(
                    projectBinding, cause: error.localizedDescription,
                )
            }
            throw error
        }
        ClaudeAPISessionSupport.noteDelegation(request.id, explicit: request.account.map { _ in account }) {
            ClaudeAccountsController.shared.account($0)?.isAPI == true
        }
        try await bindRequestedModel(&action, request: request, account: account)
    }

    /// The requester's model and effort win over the plan's once its own catalog confirms them.
    func bindRequestedModel(
        _ action: inout OrchestratorAction, request: DelegationRequest, account: AccountID,
    ) async throws {
        guard request.model != nil || request.reasoning != nil else { return }
        let model = request.model ?? action.model
        try WorkerModelCompatibility.require(provider: WorkerProvider.requested(action.provider), model: model)
        await modelCatalogController.load(accountID: account)
        let selection = try WorkerModelCompatibility.delegationSelection(
            model: model, reasoning: request.reasoning, catalog: modelCatalogController.state(for: account),
        )
        (action.model, action.reasoning) = (selection.model, selection.reasoningEffort)
    }

    /// An external provider-less request has no parent coordinator turn. Assess its complete
    /// task, goal, reason and contract with one admitted temporary assessor, then accept only a
    /// provider/account/model/effort that is still in the fresh candidate list.
    func bindExternalDelegationAccount(
        _ action: inout OrchestratorAction, request: DelegationRequest, project: PersistedProject,
    ) async throws {
        if try await bindProjectBoundExternalAccount(&action, request: request, project: project) {
            return
        }
        guard request.account == nil, action.provider == nil else {
            try await bindDelegationAccount(&action, request: request, parent: nil)
            return
        }
        if let taskClass = Self.externalRouteClass(request) {
            let codex = codexClassFallback(taskClass, parent: nil, projectID: project.id)
            action.provider = (codex == nil ? WorkerProvider.claude : .codex).rawValue
            return
        }
        try await assessExternalDelegationAccount(&action, request: request, project: project)
    }

    private func assessExternalDelegationAccount(
        _ action: inout OrchestratorAction, request: DelegationRequest, project: PersistedProject,
    ) async throws {
        let offered = await newSessionTaskCandidates(projectID: project.id)
        let routingTask = Self.externalRoutingTask(request)
        let selection = try NewSessionTaskRequest(
            projectID: project.id, projectName: project.name, projectPath: project.canonicalPath,
            provider: nil, task: routingTask, candidates: offered.candidates, unavailable: offered.unavailable,
        )
        guard let controller = orchestration, controller.state.settings.enabled, !controller.isPaused else {
            throw WorkerUnavailable(reason: String(
                localized: "Der Orchestrator ist für die automatische externe Auswahl nicht verfügbar.", bundle: .main,
            ))
        }
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: nil, project: project.id)
        let authorize = externalDelegationAuthorization(project: project, permit: permit)
        let proposed = try await controller.boundSessionStart(
            selection, busyWait: CockpitDelegationDeferrals.busyWait, turnLimit: CockpitDelegationDeferrals.turnLimit,
            authorize: authorize,
        ).bound
        try await selection.requireStillOffered(
            proposed, in: newSessionTaskCandidates(projectID: project.id).candidates,
        )
        action.provider = proposed.provider
        action.account = proposed.account
        action.model = proposed.model
        action.reasoning = proposed.reasoning
        let account = try workerExecutionAccount(
            action, provider: WorkerProvider.requested(action.provider), parent: nil, explicit: nil,
        )
        try await bindRequestedModel(&action, request: request, account: account)
    }

    /// A class without a model routes the worker (`routeExternalByClass`), which replaces the assessor's
    /// provider, model and effort anyway: no assessor turn then, so a paused orchestrator declines nothing
    /// (ac239090 routine, 0e09c9ff mechanical, 26.10.2026). Jev's class is known only after binding.
    static func externalRouteClass(_ request: DelegationRequest) -> DelegationTaskClass? {
        request.model == nil ? request.taskClass : nil
    }

    /// With a task class and no model the class routes the worker later, so an effort alone is not bound
    /// (and possibly refused) against the assessor's model first; the class route notes it as dropped.
    static func externalBindingRequest(_ request: DelegationRequest) -> DelegationRequest {
        guard request.model == nil, request.taskClass != nil else { return request }
        var binding = request
        binding.reasoning = nil
        return binding
    }

    static func externalRoutingTask(
        _ request: DelegationRequest, origin: String = "Externer delegierter Auftrag.",
    ) -> String {
        let contract = request.contract.map { WorkerBrief.contractSection($0, task: request.task) } ?? ""
        return [
            origin,
            "Aufgabe: \(request.task)",
            "Eigenes Goal: \(request.goal ?? request.task)",
            "Begründung: \(request.reason ?? "keine")",
            contract,
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func externalDelegationAuthorization(
        project: PersistedProject, permit: CockpitGlobalStopPermit,
    ) -> @Sendable () async throws -> Void {
        {
            try await MainActor.run {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: project.id)
                guard projectController.listedProjects.contains(where: {
                    $0.id == project.id && $0.canonicalPath == project.canonicalPath
                }) else { throw NewSessionTaskRequest.Failure.wrongProject }
            }
        }
    }

    /// The provider whose store holds the named account (OpenCode lookup uses `.standard` defaults).
    func accountProvider(_ reference: String) -> String? {
        accountProvider(reference, openCodeDefaults: .standard)
    }

    private static func applyDelegationMode(_ action: inout OrchestratorAction, request: DelegationRequest) {
        action.goal = request.goal ?? action.goal
        action.planFirst = request.planFirst ?? action.planFirst
        let effectiveMode = request.agentMode ?? request.contract?.agentMode
        if effectiveMode == .plan {
            action.planFirst = true
        }
        if action.contract != nil, action.contract?.agentMode == nil {
            action.contract?.agentMode = effectiveMode
        }
        if let effectiveMode {
            action.agentMode = effectiveMode.rawValue
        }
        action.skipInterview = true
    }

    func externalDelegationIsApproved(_ action: OrchestratorAction, request: DelegationRequest) -> Bool {
        guard let settings = orchestration?.state.settings, settings.confirmsYesNoAutomatically else { return false }
        let text = [
            request.task, request.reason ?? "", request.goal ?? "",
            action.contract.map { WorkerBrief.contractSection($0, task: request.task) } ?? "",
        ].joined(separator: "\n")
        return !settings.yoloKeepsSensitiveQuestions
            || !OrchestrationProtectedGround.concerns(text, publishingStrictly: false)
    }

    static func externalWorkerAction(
        _ request: DelegationRequest, project: PersistedProject, coordinator _: OrchestrationCoordinatorProvider?,
    ) -> OrchestratorAction {
        var contract = request.contract
        if let mode = request.agentMode ?? contract?.agentMode, contract != nil, contract?.agentMode == nil {
            contract?.agentMode = mode
        }
        let effectiveMode = request.agentMode ?? contract?.agentMode
        let planFirst = request.planFirst ?? (effectiveMode == .plan ? true : nil)
        return OrchestratorAction(
            kind: .startSession, project: project.canonicalPath, provider: request.provider,
            task: request.task, goal: request.goal, worktree: true, contract: contract,
            account: request.account, handoffID: request.id, planFirst: planFirst,
            taskClass: request.taskClass, placement: request.placement,
            agentMode: effectiveMode?.rawValue, skipInterview: true,
        )
    }

    static func externalDelegationProject(_ path: String, in projects: [PersistedProject]) -> PersistedProject? {
        let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
        return projects.first { URL(fileURLWithPath: $0.canonicalPath).standardizedFileURL.path == wanted }
    }

    static func saveExternalReceipt(_ receipt: inout ExternalDelegationReceipt, in inbox: DelegationInbox) {
        if let current = inbox.externalReceipt(id: receipt.id),
           [.reported, .declined, .forwarded].contains(current.state) {
            return
        }
        receipt.updatedAt = Date()
        do {
            try inbox.save(receipt)
        } catch {
            let id = receipt.id
            CockpitOrchestrationLog.logger.error(
                "external delegation \(id, privacy: .public) receipt: \(error, privacy: .public)",
            )
        }
    }
}
