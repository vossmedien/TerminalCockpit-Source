import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

enum CockpitProjectLeadPreparation {
    case bound(ProjectLeadBinding)
    case dormant(ProjectLeadAssignment)
    case launch(ProjectLeadAssignment)
    case waiting(ProjectLeadAssignment)
    case unresolved
}

enum CockpitProjectLeadCandidate {
    case selected(WorkspaceSession)
    case empty
    case ambiguous
    case unresolved
}

extension CockpitRootView {
    /// Startup passes no request. A first real request persists its original native launch intent before claim.
    func prepareAutomaticProjectLead(
        for projectID: ProjectID, requestID: UUID? = nil,
        inventoryIsReady: @MainActor () -> Bool,
        persistLaunch: (@MainActor (ProjectLeadAssignment, ProjectLeadAssignment.Provisioning) async throws -> Void)? =
            nil,
    ) async throws -> CockpitProjectLeadPreparation {
        guard let controller = orchestration, inventoryIsReady(), projectLeadProjectExists(projectID) else {
            return .unresolved
        }
        let assignment = try await controller.ensureProjectLeadAssignment(for: projectID)
        guard inventoryIsReady(), projectLeadProjectExists(projectID) else { return .unresolved }
        switch controller.projectLeadAssignmentStatus(for: projectID) {
        case let .bound(binding):
            guard projectLeadSession(binding) != nil else { return .unresolved }
            guard requestID != nil,
                  reserveBlocksClosedProjectLead(binding, handbackLeads: observedHandbackLeads)
            else { return .bound(binding) }
            try await retireReserveBlockedProjectLead(
                binding, requireSuccessor: { _ = try projectLeadSuccessorAccount() },
                stillReplaceable: { fresh in
                    let leads = fresh.map { $0 + (observedHandbackLeads ?? []) }
                    return reserveBlocksClosedProjectLead(binding, handbackLeads: leads)
                },
                readHandbackLeads: {
                    try? await DelegationInbox.standard.completionObservation().handbacks
                        .map(\.lead.identity.sessionID)
                },
            )
            guard inventoryIsReady(), projectLeadProjectExists(projectID),
                  case let .dormant(successor) = controller.projectLeadAssignmentStatus(for: projectID)
            else { return .unresolved }
            return try await prepareDormantProjectLead(
                successor, requestID: requestID, inventoryIsReady: inventoryIsReady, persistLaunch: persistLaunch,
            )
        case let .provisioning(claimed): return .waiting(claimed)
        case .unassigned, .unresolved: return .unresolved
        case .dormant:
            return try await prepareDormantProjectLead(
                assignment, requestID: requestID, inventoryIsReady: inventoryIsReady, persistLaunch: persistLaunch,
            )
        }
    }

    struct ReserveBlockedLead {
        var confirmedReserve: Bool
        var running: Bool
        var visible: Bool
        var changingAccount: Bool
        var pendingInput: Bool
        /// Handbacks, campaign deliveries or worker reports bound to the old lead keep it in place.
        var openObligations: Bool
    }

    /// A closed lead on a confirmed reserve can neither be reopened nor take input there, so a concrete
    /// request may let a new lead take over. An unverified usage read never replaces a lead.
    static func replacesReserveBlockedProjectLead(_ lead: ReserveBlockedLead) -> Bool {
        lead.confirmedReserve && !lead.running && !lead.visible && !lead.changingAccount && !lead.pendingInput
            && !lead.openObligations
    }

    /// An unread handback observation counts as open: nothing proves the old lead owes no acceptance.
    static func projectLeadHasOpenObligations(
        _ binding: ProjectLeadBinding, handbackLeads: [SessionID]?, campaigns: [ProjectLeadCampaign],
        waitingReport: Bool,
    ) -> Bool {
        guard let handbackLeads, !waitingReport, !handbackLeads.contains(binding.sessionID) else { return true }
        return campaigns.contains { campaign in
            campaign.status != .completed && campaign.deliveries.contains {
                $0.projectID == binding.projectID && $0.status != .completed
                    && $0.binding?.sessionID == binding.sessionID
            }
        }
    }

    /// The debounced observation alone may miss a handback that just arrived; nil means unread.
    var observedHandbackLeads: [SessionID]? {
        CockpitLeadHandbackObservation.snapshot.map { _ in
            CockpitLeadHandbackObservation.receipts.map(\.lead.identity.sessionID)
        }
    }

    func reserveBlocksClosedProjectLead(
        _ binding: ProjectLeadBinding, handbackLeads: [SessionID]?,
    ) -> Bool {
        guard let lead = projectLeadSession(binding) else { return false }
        let reserves = CockpitAccountWorkReserve.shared
        let confirmed = reserves.blocked[lead.accountID] != nil && reserves.reserves[lead.accountID].map {
            CockpitAccountWorkReserve.requiresWorkProtection(usageController.state(for: lead.accountID), reserve: $0)
        } == true
        return Self.replacesReserveBlockedProjectLead(.init(
            confirmedReserve: confirmed,
            running: runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true,
            visible: workspaceTiles.isVisible(lead.id),
            changingAccount: CockpitNativeThreadMutation.isInProgress(lead.id),
            pendingInput: Self.pendingAccountTransferLeadInput(
                NativeInstructionJournal.shared.records.values.map(\.receipt), binding: binding,
            ) != nil,
            openObligations: Self.projectLeadHasOpenObligations(
                binding,
                handbackLeads: handbackLeads,
                campaigns: orchestration?.state.projectLeadCampaigns ?? [],
                waitingReport: hasWaitingProjectLeadHandback(binding),
            ),
        ))
    }

    /// Retires only while global and project STOP, the successor's reserve gate and the replacement
    /// reason still hold; handbacks are read from the inbox itself before the update.
    /// The old session, history, Goal and its account reserve stay untouched.
    func retireReserveBlockedProjectLead(
        _ binding: ProjectLeadBinding, requireSuccessor: @escaping @MainActor () throws -> Void,
        stillReplaceable: @escaping @MainActor ([SessionID]?) -> Bool,
        readHandbackLeads: @MainActor () async -> [SessionID]?,
        requireWorkAllowed: @escaping @MainActor () throws -> Void = {
            _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        },
    ) async throws {
        guard let controller = orchestration else { throw ProjectLeadBindingError.invalid }
        let handbackLeads = await readHandbackLeads()
        let authorize: @MainActor () throws -> Void = {
            try requireWorkAllowed()
            try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: binding.projectID)
            try requireSuccessor()
            guard stillReplaceable(handbackLeads) else { throw ProjectLeadBindingError.invalid }
        }
        try authorize()
        guard controller.projectLead(for: binding.projectID) == binding else { throw ProjectLeadBindingError.invalid }
        // The controller already requires this exact sole binding; its lookup is fenced during the update.
        try await controller.retireObsoleteProjectLead(binding, authorize: authorize)
    }

    private func projectLeadSuccessorAccount() throws -> AccountID {
        let provider = Self.projectLeadProvider(orchestration?.state.settings.modelStrategy.selection)
        return try selectedWorkerAccount(provider, preferring: nil, explicit: nil)
    }

    private func prepareDormantProjectLead(
        _ assignment: ProjectLeadAssignment, requestID: UUID?, inventoryIsReady: @MainActor () -> Bool,
        persistLaunch: (@MainActor (ProjectLeadAssignment, ProjectLeadAssignment.Provisioning) async throws -> Void)?,
    ) async throws -> CockpitProjectLeadPreparation {
        guard let requestID else { return .dormant(assignment) }
        guard let persistLaunch, let controller = orchestration else { return .unresolved }
        try requireAutomaticProjectLeadLaunchAllowed(assignment, inventoryIsReady: inventoryIsReady)
        let reservation = ProjectLeadAssignment.Provisioning(
            requestID: requestID, sessionID: assignment.provisioningSessionID,
        )
        // This callback writes/readbacks the existing native journal only; it must not launch or deliver.
        try await persistLaunch(assignment, reservation)
        let claimed = try await controller.claimProjectLeadProvisioning(assignment, requestID: requestID) {
            try requireAutomaticProjectLeadLaunchAllowed(assignment, inventoryIsReady: inventoryIsReady)
        }
        return .launch(claimed)
    }

    /// Use before/after every native await and together with the original account/plan/STOP permit at the effect.
    func requireAutomaticProjectLeadLaunch(
        _ assignment: ProjectLeadAssignment, inventoryIsReady: @MainActor () -> Bool,
    ) throws {
        guard let controller = orchestration else { throw ProjectLeadBindingError.invalid }
        try controller.requireProjectLeadProvisioning(assignment)
        try requireAutomaticProjectLeadLaunchAllowed(assignment, inventoryIsReady: inventoryIsReady)
    }

    private func requireAutomaticProjectLeadLaunchAllowed(
        _ assignment: ProjectLeadAssignment, inventoryIsReady: @MainActor () -> Bool,
    ) throws {
        guard inventoryIsReady(), projectLeadProjectExists(assignment.projectID),
              !CockpitRunningSessionMemory.isTerminating,
              !CockpitScopeStopCenter.shared.blocksRestore(
                  session: assignment.provisioningSessionID, project: assignment.projectID,
              ) else { throw ProjectLeadBindingError.invalid }
        _ = try CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: assignment.provisioningSessionID, project: assignment.projectID,
        )
    }

    private func projectLeadProjectExists(_ projectID: ProjectID) -> Bool {
        projectController.listedProjects.filter { $0.id == projectID }.count == 1
    }

    func automaticProjectLeadCandidate(
        for projectID: ProjectID, excludingReserved: SessionID? = nil,
    ) -> CockpitProjectLeadCandidate {
        guard let rootDirectory = projectController.listedProjects.first(where: { $0.id == projectID })?.canonicalPath
        else { return .unresolved }
        var excluded = Set(CockpitWorkerLinks.shared.links.keys)
        if let excludingReserved {
            excluded.insert(excludingReserved)
        }
        return Self.automaticProjectLeadCandidate(
            projectID: projectID, sessions: workspaceSessions.filter { !$0.isClaudeSession }, excluded: excluded,
            coordinatorThreadID: orchestration?.state.settings.orchestratorThreadID, rootDirectory: rootDirectory,
        )
    }

    /// Existing originals win; active child tiles and the global coordinator are not automatic candidates.
    static func automaticProjectLeadCandidate(
        projectID: ProjectID, sessions: [WorkspaceSession], excluded: Set<SessionID>, coordinatorThreadID: String?,
        rootDirectory: String,
    ) -> CockpitProjectLeadCandidate {
        let originals = sessions.filter {
            $0.projectID == projectID && !excluded.contains($0.id)
                && $0.path == rootDirectory
                && (coordinatorThreadID == nil || $0.threadID != coordinatorThreadID)
        }
        guard Set(originals.map(\.id)).count == originals.count,
              !originals
              .contains(where: { $0.restoration != .none || $0.activity == .starting || $0.activity == .stopping })
        else { return .unresolved }
        let candidates = originals
            .filter { $0.threadID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        let keys = candidates.map { "\($0.accountID)|\($0.effectiveHistoryAccountID)|\($0.threadID ?? "")" }
        guard Set(keys).count == candidates.count else { return .unresolved }
        guard !candidates.isEmpty else { return .empty }
        guard candidates.count == 1 else { return .ambiguous }
        return .selected(candidates[0])
    }
}
