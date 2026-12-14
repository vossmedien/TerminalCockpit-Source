import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import SessionFeature

/// The helper binds a tile/account, not a historical thread. Admission captures the current native
/// lead binding; later approval may not retarget it. This is the existing local inbox policy boundary.
struct CockpitProjectLeadDelegationSource: Codable, Equatable, Sendable {
    let binding: ProjectLeadBinding
    let path: String
    let runtimeIdentifier: String

    static func matches(_ request: DelegationRequest, lead: WorkspaceSession, binding: ProjectLeadBinding) -> Bool {
        let explicitThread = request.sourceThreadID
        let explicitSourceMatches = request.sourceBindingIsExplicit != true || (
            explicitThread != nil && explicitThread == lead.threadID && explicitThread == binding.threadID
        )
        return request.externalAgentID == nil
            && request.sessionID?.lowercased() == lead.id.rawValue.uuidString.lowercased()
            && request.accountID?.lowercased() == lead.accountID.rawValue.uuidString.lowercased()
            && request.workingDirectory == lead.path
            && explicitSourceMatches
            && binding.sessionID == lead.id && binding.projectID == lead.projectID
            && binding.accountID == lead.accountID && binding.historyAccountID == lead.effectiveHistoryAccountID
            && binding.threadID == lead.threadID
    }

    /// The lead's own session and folder; account and thread are left to `matches`.
    static func isOwnRequest(
        _ request: DelegationRequest,
        lead: WorkspaceSession,
        binding: ProjectLeadBinding,
    ) -> Bool {
        request.externalAgentID == nil
            && request.sessionID?.lowercased() == lead.id.rawValue.uuidString.lowercased()
            && request.workingDirectory == lead.path
            && binding.sessionID == lead.id && binding.projectID == lead.projectID
    }

    func isCurrent(
        binding current: ProjectLeadBinding?, lead: WorkspaceSession, context: OrchestrationSessionContext?,
    ) -> Bool {
        guard current == binding, lead.id == binding.sessionID, lead.projectID == binding.projectID,
              lead.accountID == binding.accountID, lead.effectiveHistoryAccountID == binding.historyAccountID,
              lead.threadID == binding.threadID, lead.path == path, let context else { return false }
        return OrchestrationCurrentSession.matches(context.identity, lead)
            && context.identity.runtimeIdentifier == runtimeIdentifier && context.workingDirectory.path == path
    }
}

extension CockpitRootView {
    func isProjectLeadDelegation(_ request: DelegationRequest) -> Bool {
        guard let lead = requester(of: request), let binding = orchestration?.projectLead(for: lead.projectID)
        else { return false }
        return CockpitProjectLeadDelegationSource.matches(request, lead: lead, binding: binding)
    }

    /// The bound lead's own request while its runtime switch has not committed, or committed since the
    /// requester was read: only account and thread may differ then. Another session or folder is no such case.
    func awaitsOwnRuntimeSwitch(_ request: DelegationRequest) -> Bool {
        guard let lead = requester(of: request), let binding = orchestration?.projectLead(for: lead.projectID),
              CockpitProjectLeadDelegationSource.isOwnRequest(request, lead: lead, binding: binding)
        else { return false }
        // The requester read before the planning awaits can predate a commit that matches now: it waits once more.
        return CockpitRuntimeSwitchTransactions.held.contains(lead.id)
            || CockpitProjectLeadDelegationSource.matches(request, lead: lead, binding: binding)
    }

    /// A lead's request, also while its own switch holds the binding back; it never waits for the coordinator.
    func isProjectLeadRequest(_ request: DelegationRequest) -> Bool {
        isProjectLeadDelegation(request) || awaitsOwnRuntimeSwitch(request)
    }

    /// A bound lead already supplied the plan. Only launch configuration needs local validation.
    func planProjectLeadDelegation(
        _ request: DelegationRequest, requester: WorkspaceSession, title: String,
    ) async -> Bool {
        guard let binding = orchestration?.projectLead(for: requester.projectID), binding.sessionID == requester.id
        else { return false }
        do {
            guard CockpitProjectLeadDelegationSource.matches(request, lead: requester, binding: binding) else {
                // 8.11.2026 (1861): until a running switch commits, the binding keeps the source account.
                if awaitsOwnRuntimeSwitch(request) {
                    throw ProjectLeadSwitchPending()
                }
                throw ProjectLeadBindingError.invalid
            }
            guard let context = orchestration?.currentContext(forSession: requester.id),
                  OrchestrationCurrentSession.matches(context.identity, requester),
                  !context.identity.runtimeIdentifier.isEmpty,
                  context.workingDirectory.path == requester.path else { throw OrchestrationError.unavailable }
            let source = CockpitProjectLeadDelegationSource(
                binding: binding, path: requester.path, runtimeIdentifier: context.identity.runtimeIdentifier,
            )
            let permit = try scopeWorkPermit(requester.id, requester.projectID)
            try requireDecompositionContract(request, projectID: requester.projectID)
            try await admitBoardTicket(request, projectID: requester.projectID, lead: requester.id) // TC#169
            try await registerDelegationDependencies(request, binding: binding)
            let action = try await projectLeadDelegationAction(request, lead: requester)
            noteNamedAPIAccount(request, action: action)
            let pending = PendingDelegation(
                id: request.id, requester: requester.id, requesterTitle: title, task: request.task,
                action: action, answer: "Der gebundene Projekt-Lead hat diesen Worker beauftragt.", projectLead: source,
            )
            _ = try projectLeadDelegationOperation(pending, permit: permit, registerAuthority: false)
            guard delegationStillNeedsPlanning(request.id) else { return true }
            // No model turn and no coordinator pause gate; global/project/lead stops still veto effects.
            CockpitWorkerLinks.shared.addApproval(pending)
            await approveManagedDelegationIfAllowed(pending, reason: request.reason)
        } catch {
            guard delegationStillNeedsPlanning(request.id) else { return true }
            if CockpitDelegationDeferrals.isRetryable(error),
               deferDelegation(request, requester: requester.id, reason: error.localizedDescription, error: error) {
                return true
            }
            declineDelegation(request.id, requester: requester.id, reason: error.localizedDescription)
        }
        return true
    }

    func projectLeadDelegationAction(
        _ original: DelegationRequest, lead: WorkspaceSession,
    ) async throws -> OrchestratorAction {
        guard let project = projectController.listedProjects.first(where: { $0.id == lead.projectID }) else {
            throw ProjectLeadBindingError.invalid
        }
        _ = try WorkerAdmission.completeContract(original.contract)
        CockpitWorkerPlans.chosen[original.id] = nil
        let prep = try prepareLeadDelegationRouting(original, projectID: project.id)
        let escalation = try await applyLineEscalation(prep.stated, lead: lead)
        let explicit = escalation.request.model != nil
        let advice = await leadJevClass(escalation.request, project: project)
        let request = escalation.isEscalated ? Self.lifted(escalation, byJev: advice.applied) : escalation.request
        let jev = escalation.isEscalated || explicit ? Self.consulted(advice, explicit: explicit) : advice
        let modelNote = Self.joinedNote(
            escalation.request.model == prep.stated.model ? prep.ignored : nil, escalation.note,
        )
        let note = Self.joinedNote(prep.bindingNote, modelNote)
        let routes = [
            { quotaSpreadRoute(request, project: project, jev: jev.applied) },
            { openCodeClassRoute(request, project: project, jev: jev.applied) },
            { registryWorkerRoute(request, project: project, jev: jev) },
        ]
        for next in routes where !explicit && !escalation.isEscalated && prep.projectBinding == nil {
            guard var route = next() else { continue }
            route.routing.note = Self.joinedNote(note, route.routing.note)
            if let planned = await registryWorkerAction(
                route, request: request, lead: lead, project: project, jev: jev,
            ) {
                let action = spendingAdjusted(
                    planned, delegation: request.id, projectID: project.id.rawValue.uuidString.lowercased(),
                    strictBinding: prep.strictBinding,
                )
                try await requireSpendingAllowed(action, project: project, delegation: request.id)
                return action
            }
        }
        return try await leadTableActionWithFallback(
            request, lead: lead, project: project, jev: jev, explicit: explicit, note: note,
            projectBinding: prep.projectBinding, strictBinding: prep.strictBinding,
        )
    }

    /// The fixed table on the provider `leadWorkerProvider` chose (reported to `chose`); a Codex fallback
    /// brings account and model.
    func leadTableAction(
        _ request: DelegationRequest, lead: WorkspaceSession, project: PersistedProject, jev: LeadJevClass?,
        explicit: Bool, note: String?, codexChoice: CodexClassFallback? = nil, strictBinding: Bool = false,
        chose: (WorkerProvider) -> Void = { _ in },
    ) async throws -> OrchestratorAction {
        let (provider, free, routed) = try leadWorkerProvider(request, project: project, jev: jev, explicit: explicit)
        let codex = codexChoice ?? routed
        chose(provider)
        var action = try Self.projectLeadWorkerAction(
            request, lead: lead, project: project, provider: provider.rawValue,
        )
        // The applied class sets the admission minimum of the automatic account choice.
        action.taskClass = WorkerTaskClassRouting.effectiveClass(
            explicit: explicit, jev: jev?.applied, lead: request.taskClass,
        ).0 ?? action.taskClass
        action.account = codex?.account.rawValue.uuidString ?? action.account
        let account = try workerExecutionAccount(action, provider: provider, parent: nil, explicit: nil, planning: true)
        CockpitWorkerPlans.note(request.id, account: account)
        action.account = account.rawValue.uuidString
        let coordinator = orchestration?.state.settings.modelStrategy.selection
        let fallback: SessionModelSelection = if let codex {
            codex.selection
        } else if let coordinator, WorkerModelCompatibility.coordinator(coordinator, serves: provider) {
            .init(model: coordinator.model, reasoningEffort: coordinator.reasoningEffort ?? "medium")
        } else {
            await workerModel(for: account, project: project, provider: provider)
        }
        let (selection, routing) = try await leadWorkerSelection(
            request, project: project, provider: provider, account: account,
            fallback: fallback, jev: jev, free: free, note: Self.joinedNote(note, codex?.note),
        )
        Self.applyLeadSelection(&action, task: request.task, selection: selection, routing: routing)
        // Planning check: the saving mode routes to its profile and refuses a remaining expensive route
        // before anything is created.
        action = spendingAdjusted(
            action, delegation: request.id, projectID: project.id.rawValue.uuidString.lowercased(),
            strictBinding: strictBinding,
        )
        // The saving mode moved the worker to its profile's provider: the chosen account no longer counts.
        CockpitWorkerPlans.chosen[request.id] = action.account == nil ? nil : CockpitWorkerPlans.chosen[request.id]
        try await requireSpendingAllowed(action, project: project, delegation: request.id, account: account)
        return action
    }

    static func projectLeadWorkerAction(
        _ request: DelegationRequest, lead: WorkspaceSession, project: PersistedProject, provider: String,
    ) throws -> OrchestratorAction {
        guard project.id == lead.projectID,
              request.targetProject.map({ Self.resolveDelegationProject($0, in: [project])?.id == project.id }) ?? true
        else { throw ProjectLeadBindingError.invalid }
        let goal = try CockpitScheduledWorkerPayload.goal(
            intentID: "worker-handoff:" + request.id, instruction: request.goal ?? request.task, kind: .autonomous,
        )
        var contract = request.contract
        if let mode = request.agentMode ?? contract?.agentMode, contract != nil, contract?.agentMode == nil {
            contract?.agentMode = mode
        }
        let effectiveMode = request.agentMode ?? contract?.agentMode
        let planFirst = request.planFirst ?? (effectiveMode == .plan ? true : nil)
        return .init(
            kind: .startSession, project: lead.projectID.rawValue.uuidString, provider: provider,
            task: request.task + (request.goal.map { "\nVollständiges Workerziel:\n" + $0 } ?? ""),
            goal: goal, worktree: true,
            link: lead.id.rawValue.uuidString, contract: contract, account: request.account,
            model: request.model, reasoning: request.reasoning, handoffID: request.id, planFirst: planFirst,
            taskClass: request.taskClass, continues: request.continues,
            placement: request.placement, allowOverlap: request.allowOverlap,
            agentMode: effectiveMode?.rawValue, skipInterview: true,
        )
    }

    /// The existing live handoff authority rechecks the original source at storage, native launch
    /// and input. Like other autonomous handoffs, missing authority after restart grants no replay.
    func projectLeadDelegationOperation(
        _ pending: PendingDelegation, permit existing: CockpitGlobalStopPermit? = nil,
        registerAuthority: Bool = true,
    ) throws -> CockpitAutonomousWorkerOperation? {
        guard let source = pending.projectLead else { return nil }
        let permit = try existing ?? CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: source.binding.sessionID, project: source.binding.projectID,
        )
        let intentID = "worker-handoff:" + pending.id
        let operation = CockpitAutonomousWorkerOperation(intentID: intentID) {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitScopeStopLatch.shared.requireAllowed(
                session: source.binding.sessionID, project: source.binding.projectID,
            )
            guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
                  let lead = projectLeadSession(source.binding), lead.id == pending.requester,
                  runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true,
                  source.isCurrent(
                      binding: orchestration?.projectLead(for: source.binding.projectID), lead: lead,
                      context: orchestration?.currentContext(forSession: lead.id),
                  ) else { throw OrchestrationError.permissionChanged }
            try requireDelegationDependencies(pending, source: source)
            try requireAutonomousWorkerCapacity(parent: lead.id, excluding: intentID)
            try requireAutonomousWorkerAdmission(pending.action, parent: lead.id, excluding: intentID)
        }
        if registerAuthority {
            try CockpitAutonomousWorkerAuthority.bind(operation, preservingExisting: true)
        } else {
            try operation.require()
        }
        return operation
    }

    /// A lead's request that names a Claude API account may start its worker there (27.10.2026), as long
    /// as the bound account is still exactly that one; a substitute or routed account never is.
    func noteNamedAPIAccount(_ request: DelegationRequest, action: OrchestratorAction) {
        let named = request.account.flatMap { try? workerAccountReference($0, provider: .claude) }
        ClaudeAPISessionSupport.noteDelegation(request.id, explicit: Self.namedAccount(named, bound: action.account)) {
            ClaudeAccountsController.shared.account($0)?.isAPI == true
        }
    }

    nonisolated static func namedAccount(_ named: AccountID?, bound: String?) -> AccountID? {
        guard let named, bound.flatMap(UUID.init(uuidString:)) == named.rawValue else { return nil }
        return named
    }
}

/// A lead's request during its own runtime switch waits for the commit instead of being declined.
struct ProjectLeadSwitchPending: LocalizedError {
    var errorDescription: String? {
        String(
            localized: "Der Projekt-Lead wechselt gerade seine Laufzeit; der Auftrag wartet auf den Abschluss.",
            bundle: .main,
        )
    }
}
