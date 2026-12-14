import AutomationDomain
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

/// Durable planned worker launch and its initial input share one journal identity.
extension CockpitRootView {
    func startWorkerHandoff(
        _ original: OrchestratorAction, parent: WorkspaceSession?, project: PersistedProject, provider: WorkerProvider,
        accountID: AccountID, delegation: String, base: String, inChat: Bool,
        launchPermit: CockpitGlobalStopPermit? = nil, execution: CockpitCompanionExecution? = nil,
        autonomous: CockpitAutonomousWorkerOperation? = nil,
        scheduledRun: ScheduledRun? = nil, authorizeEffect: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> SessionID {
        let action = try scheduledRun == nil ? original : CockpitScheduledWorkerGoal.boundAction(
            original, goal: effectiveWorkerGoal(original), intentID: "worker-handoff:" + delegation,
        )
        try requireWorkerStartSources(execution, autonomous: autonomous)
        let permit = try launchPermit ?? CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitScopeStopLatch.shared.requireAllowed(session: parent?.id, project: project.id)
        let intentID = "worker-handoff:" + delegation
        let journal = NativeInstructionJournal.shared
        if let stored = try await journal.lookup(intentID) {
            try requireScheduledWorkerBinding(stored.receipt, run: scheduledRun)
            try bindCompanionWorkerExecution(execution, receipt: stored.receipt)
            try requireStoredWorkerPlan(
                stored, action: action, project: project, accountID: accountID, provider: provider, parent: parent,
            )
            return try await resumeWorkerHandoff(
                action,
                record: stored,
                parent: parent,
                project: project,
                provider: provider,
                delegation: delegation,
                permit: permit,
            )
        }
        let record = try await claimWorkerHandoff(
            action, parent: parent, project: project, provider: provider, accountID: accountID,
            delegation: delegation, location: (base, inChat),
            authority: (execution, autonomous, scheduledRun, authorizeEffect),
        )
        return try await resumeWorkerHandoff(
            action, record: record, parent: parent, project: project, provider: provider, delegation: delegation,
            permit: permit,
        )
    }

    private func claimWorkerHandoff(
        _ action: OrchestratorAction, parent: WorkspaceSession?, project: PersistedProject, provider: WorkerProvider,
        accountID: AccountID, delegation: String, location: (base: String, inChat: Bool),
        authority: (
            companion: CockpitCompanionExecution?, autonomous: CockpitAutonomousWorkerOperation?,
            scheduledRun: ScheduledRun?, authorizeEffect: (@Sendable () async throws -> Void)?,
        ),
    ) async throws -> NativeInstructionRecord {
        let (execution, autonomous, scheduledRun, authorizeEffect) = authority
        try requireWorkerStartSources(execution, autonomous: autonomous)
        let place = try await workerDirectory(
            action, provider: provider, parent: parent, project: project, base: location.base, delegation: delegation,
            inChat: location.inChat, executionAccountID: accountID,
            authorizeGitLaunch: autonomous?.authorizeStorage ?? execution?.authorizeStorage,
            authorizeAsyncGitLaunch: authorizeEffect,
        )
        return try await releasingUnclaimedWorktree(place, intentID: "worker-handoff:" + delegation, project: project) {
            try requireWorkerStartSources(execution, autonomous: autonomous)
            try await authorizeEffect?()
            let plan = try await workerLaunchPlan(
                action, project: project, parent: parent, provider: provider, accountID: accountID,
                directory: place.directory, intentID: "worker-handoff:" + delegation, branch: place.branch,
            )
            try requireWorkerStartSources(execution, autonomous: autonomous)
            try await authorizeEffect?()
            let text = await plannedWorkerBody(
                action, parent: parent, plan: plan, delegation: delegation, branch: place.branch,
            )
            var receipt = plannedWorkerReceipt(plan, project: project, accountID: accountID, text: text)
            try bindWorkerReceiptAuthorization(
                &receipt, companion: execution, autonomous: autonomous, scheduledRun: scheduledRun,
            )
            try await authorizeEffect?()
            try bindCompanionWorkerExecution(execution, receipt: receipt)
            try requireLaunchablePlan(plan, receipt: receipt, project: project, delegation: delegation)
            return try await NativeInstructionJournal.shared.claim(.init(
                receipt: receipt, text: text, senderIdentifier: SessionInputSender.orchestrator.rawValue,
                workDraft: action.workDraft,
            ))
        }
    }

    private func resumeWorkerHandoff(
        _ action: OrchestratorAction, record: NativeInstructionRecord, parent: WorkspaceSession?,
        project: PersistedProject, provider: WorkerProvider, delegation: String,
        permit: CockpitGlobalStopPermit,
    ) async throws -> SessionID {
        let receipt = record.receipt
        try CockpitAutonomousWorkerAuthority.require(receipt)
        try requireCompanionInstructionExecution(receipt)
        guard let plan = receipt.launchPlan else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        if let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }) {
            return try await resumeBoundWorkerHandoff(
                action, receipt: receipt, session: session, parent: parent, project: project,
                permit: permit, delegation: delegation,
            )
        }
        guard receipt.launchState == .planned, workerParentMatches(plan),
              reservedWorkerIDIsAvailable(receipt.target.sessionID) else {
            throw NativeControlError(
                "Workerstart ungeklärt; bestehendes Ziel abgleichen, keinen zweiten Worker starten.",
            )
        }
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitAutonomousWorkerAuthority.require(receipt)
        try await requireScheduledWorkerExecution(receipt)
        guard try await NativeInstructionJournal.shared.beginPlannedLaunch(receipt.intentID) else {
            throw NativeControlError(
                "Dieser Workerstart gehört bereits einem anderen Versuch; bestehenden Beleg verwenden.",
            )
        }
        return try await performWorkerHandoff(
            action,
            record: record,
            parent: parent,
            project: project,
            provider: provider,
            delegation: delegation,
            permit: permit,
        )
    }

    private func resumeBoundWorkerHandoff(
        _ action: OrchestratorAction, receipt: NativeInstructionReceipt, session: WorkspaceSession,
        parent: WorkspaceSession?, project: PersistedProject, permit: CockpitGlobalStopPermit, delegation: String,
    ) async throws -> SessionID {
        guard Self.plannedWorkerMatches(receipt, session: session),
              [.launching, .unknown, .bound].contains(receipt.launchState) else {
            let state = String(describing: receipt.launchState)
            CockpitOrchestrationLog.logger.error(
                "worker handoff \(receipt.intentID, privacy: .public) bound mismatch \(state, privacy: .public)",
            )
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        let target = await nativeInstructionTarget(session)
        try CockpitAutonomousWorkerAuthority.require(receipt)
        _ = try await NativeInstructionJournal.shared.bindPlannedLaunch(receipt.intentID, to: target)
        if let planMode = receipt.launchPlan?.agentMode {
            CockpitSessionAgentModes.shared.set(planMode, for: session.id)
        }
        return try await finishWorkerHandoff(
            action, receiptID: receipt.intentID, parent: parent, project: project,
            permit: permit, delegation: delegation,
        )
    }

    private func performWorkerHandoff(
        _ action: OrchestratorAction, record: NativeInstructionRecord, parent: WorkspaceSession?,
        project: PersistedProject, provider: WorkerProvider, delegation: String,
        permit: CockpitGlobalStopPermit,
    ) async throws -> SessionID {
        let receipt = record.receipt
        try CockpitAutonomousWorkerAuthority.require(receipt)
        try requireCompanionInstructionExecution(receipt)
        guard let plan = receipt.launchPlan else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        do {
            CockpitWorkerStartAttempts.watch(receipt.target.sessionID, delegation: delegation)
            try requirePlannedWorkerStart(
                plan, provider: provider, project: project, sessionID: receipt.target.sessionID,
            )
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            let actionMode = action.agentMode.flatMap(NativeAgentMode.init(rawValue:))
            let mode = plan.agentMode ?? actionMode ?? action.contract?.agentMode
                ?? (plan.planApproval != nil ? .plan : .standard)
            let tile = try await launchWorker(
                provider, project: project, directory: plan.workingDirectory, preferring: parent,
                model: plan.model, reasoning: plan.reasoningEffort, accountID: receipt.target.accountID,
                taskClass: plan.taskClass, reservedSessionID: receipt.target.sessionID, placement: plan.placement,
                requirements: CockpitRemoteWorkers.requirements(for: action.contract, task: action.task),
                permissions: plan.permissions, startsInPlan: plan.planApproval != nil || mode == .plan,
                spendingDelegation: delegation, authorizeLaunch: {
                    try requireWorkerLaunchAuthorization(
                        receipt, project: project, provider: provider, parent: parent, permit: permit,
                    )
                },
                authorizeAsyncLaunch: { try await requireScheduledWorkerExecution(receipt) },
                openCodeBrief: provider == .opencode || provider == .antigravity ? record.text : nil,
                agentMode: mode, skipInterview: action.skipInterview ?? true,
            )
            return try await settleLaunchedWorkerHandoff(
                action, tile: tile, receipt: receipt, mode: (provider, mode),
                scope: (parent, project, delegation, permit),
            )
        } catch {
            try await settleFailedWorkerLaunch(receipt, project: project, error: error)
            throw error
        }
    }

    private func settleLaunchedWorkerHandoff(
        _ action: OrchestratorAction, tile: SessionID, receipt: NativeInstructionReceipt,
        mode: (provider: WorkerProvider, agentMode: NativeAgentMode),
        scope: (WorkspaceSession?, PersistedProject, String, CockpitGlobalStopPermit),
    ) async throws -> SessionID {
        CockpitSessionAgentModes.shared.set(mode.agentMode, for: tile)
        if mode.provider == .antigravity, mode.agentMode == .goal, let goal = effectiveWorkerGoal(action) {
            CockpitSessionAgentModes.shared.setActiveGoal(goal, for: tile)
        }
        _ = CockpitWorkerStartAttempts.endWatch(receipt.target.sessionID)
        guard let session = workspaceSessions.first(where: { $0.id == tile }),
              Self.plannedWorkerMatches(receipt, session: session) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        let target = await settledNativeInstructionTarget(session)
        _ = try await NativeInstructionJournal.shared.bindPlannedLaunch(receipt.intentID, to: target)
        return try await finishWorkerHandoff(
            action, receiptID: receipt.intentID, parent: scope.0, project: scope.1,
            permit: scope.3, delegation: scope.2, retainsPendingReportHistory: true,
        )
    }

    private func finishWorkerHandoff(
        _ action: OrchestratorAction, receiptID: String, parent: WorkspaceSession?, project: PersistedProject,
        permit: CockpitGlobalStopPermit, delegation: String,
        retainsPendingReportHistory: Bool? = nil,
    ) async throws -> SessionID {
        guard let record = try await NativeInstructionJournal.shared.lookup(receiptID),
              record.receipt.launchState == .bound, let plan = record.receipt.launchPlan,
              let session = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
              Self.plannedWorkerMatches(record.receipt, session: session), workerParentMatches(plan) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        try CockpitAutonomousWorkerAuthority.require(record.receipt)
        try requireCompanionInstructionExecution(record.receipt)
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        let tile = session.id
        let hasOwner = CockpitWorkerLinks.shared.links[tile] != nil
            || CockpitOrchestratorWorkers.all().values.contains { $0.tile == tile.rawValue }
        guard !hasOwner || matchingWorkerHandoff(record.receipt) != nil else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        if !hasOwner, record.receipt.phase == .waiting {
            bindWorker(
                tile,
                action: action,
                parent: parent,
                project: project,
                delegation: delegation,
                place: (plan.workingDirectory, plan.branch),
                handoff: .init(intentID: receiptID, goal: effectiveWorkerGoal(action)),
                retainsPendingReportHistory: retainsPendingReportHistory,
            )
            titleWorker(tile, for: action)
            CockpitSessionRoles.shared.set(SessionRole(name: action.role ?? "Worker", color: .green), for: tile)
        }
        await deliverWorkerBrief(
            record, tile: tile, providerIdentifier: plan.providerIdentifier, goal: effectiveWorkerGoal(action),
        )
        return tile
    }
}

extension CockpitRootView {
    private func requireStoredWorkerPlan(
        _ stored: NativeInstructionRecord, action: OrchestratorAction, project: PersistedProject,
        accountID: AccountID, provider: WorkerProvider, parent: WorkspaceSession?,
    ) throws {
        let receipt = stored.receipt
        guard let plan = receipt.launchPlan, try plan.contractDigest == Self.workerContractDigest(action),
              receipt.target.accountID == accountID, receipt.target.projectID == project.id,
              plan.providerIdentifier == provider.rawValue, plan.parentSessionID == parent?.id,
              workerParentMatches(plan), try plan.permissions == orchestratorWorkerPermissions(
                  for: project.id, sessionID: receipt.target.sessionID,
                  provider: WorkerProvider.requested(plan.providerIdentifier),
              ) else {
            CockpitOrchestrationLog.logger.error("worker handoff \(receipt.intentID, privacy: .public) plan mismatch")
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
    }

    private func requireLaunchablePlan(
        _ plan: NativeInstructionLaunchPlan, receipt: NativeInstructionReceipt,
        project: PersistedProject, delegation: String,
    ) throws {
        let intentID = "worker-handoff:" + delegation
        let current = try orchestratorWorkerPermissions(
            for: project.id, sessionID: receipt.target.sessionID,
            provider: WorkerProvider.requested(plan.providerIdentifier),
        )
        guard plan.permissions == current, reservedWorkerIDIsAvailable(receipt.target.sessionID) else {
            CockpitOrchestrationLog.logger.error("worker handoff \(intentID, privacy: .public) plan invalid")
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
    }
}
