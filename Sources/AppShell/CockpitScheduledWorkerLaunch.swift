import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import SchedulingFeature

/// Uses the existing instruction journal; its durable claim is the only grant for worktree/TUI effects.
@MainActor
enum CockpitScheduledWorkerLaunch {
    struct Location: Equatable, Sendable {
        let directory: String
        let branch: String
    }

    @MainActor
    struct Support {
        /// Read-only planning: no Git/process/config write, no worktree creation.
        let planWorktree: @MainActor (URL, String) async throws -> Location
        /// Create exactly the saved location; a collision must fail, never choose another suffix.
        let createWorktree: @MainActor (
            URL, Location, @escaping @Sendable () throws -> Void,
            @escaping @MainActor @Sendable () async throws -> Void,
        ) async throws -> Location

        /// The existing Git boundary preserves the journal's reserved target; no threadless tile is persisted.
        static let live = Support(
            planWorktree: { repository, name in
                let plan = try GitWorktrees.plan(in: repository, name: name)
                return Location(directory: plan.directory.path, branch: plan.branch)
            },
            createWorktree: { repository, location, authorize, authorizeAsync in
                let plan = try GitWorktrees.Plan(
                    repository: repository, directory: URL(fileURLWithPath: location.directory),
                    branch: location.branch,
                )
                let created = try await GitWorktrees.create(
                    exactPlan: plan, executor: CockpitGitWorkspace.executor, authorizeLaunch: authorize,
                    authorizeAsyncLaunch: authorizeAsync,
                )
                return Location(directory: created.directory.path, branch: created.branch)
            },
        )
    }

    static var support = Support.live

    static func record(
        plan: NativeInstructionLaunchPlan, run: ScheduledRun, target: NativeInstructionTarget,
    ) throws -> NativeInstructionRecord {
        guard plan.handoffID == run.id, target.threadID == nil, target.runtimeRevision == nil,
              plan.parentSessionID == nil,
              try plan.requestedGoalDigest == (CockpitScheduledWorkerPayload.goalDigest(for: run)),
              target.engineIdentifier == (plan.providerIdentifier == "claude" ? "claude" : "codex") else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        let draft = try CockpitScheduledWorkSpecification.draft(for: run, workingDirectory: plan.workingDirectory)
        let payload = try CockpitScheduledWorkerPayload.instruction(run, workDraft: draft, launchPlan: plan)
        var receipt = NativeInstructionReceipt(
            receiptID: UUID(), intentID: run.id,
            payloadDigest: CockpitRootView.nativeInstructionPayloadDigest(
                payloadIdentity: payload.identity, text: payload.text,
            ), target: target, queuedAt: Date(), updatedAt: Date(), phase: .waiting, launchPlan: plan,
        )
        receipt.authorizationID = run.id
        receipt.authorizationScope = "scheduled"
        return .init(
            receipt: receipt,
            text: payload.text,
            senderIdentifier: SessionInputSender.user.rawValue,
            workDraft: draft,
        )
    }

    /// Only the journal's durable CAS authorizes the worker binding, worktree or process effect.
    static func perform(
        _ record: NativeInstructionRecord, journal: NativeInstructionJournal,
        prepare: @MainActor (NativeInstructionRecord) async throws -> Void,
        launch: @MainActor (NativeInstructionRecord) async throws -> NativeInstructionTarget,
    ) async throws -> NativeInstructionReceipt {
        let intent = record.receipt.intentID
        guard try await journal.beginPlannedLaunch(intent) else {
            guard let existing = try await journal.lookup(intent) else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            return existing.receipt
        }
        do {
            guard let claimed = try await journal.lookup(intent) else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            try await prepare(claimed)
            let target = try await launch(claimed)
            return try await journal.bindPlannedLaunch(intent, to: target)
        } catch {
            // A failing effect may already have happened; no automatic creation/replay follows.
            try await journal.markLaunchUnknown(intent)
            throw error
        }
    }

    static func delivery(_ receipt: NativeInstructionReceipt) -> ScheduledDelivery {
        if receipt.launchPlan != nil, [.launching, .unknown].contains(receipt.launchState) {
            return .unknown("Workerstart ungeklärt; nur das gespeicherte Ziel abgleichen, keinen Zweitstart.")
        }
        return CockpitAutomationReceipt.scheduled(receipt)
    }

    static func retains(_ worker: OrchestratorWorker, receipt: NativeInstructionReceipt?) -> Bool {
        guard let intent = worker.handoff?.intentID else { return false }
        let handoff = intent.hasPrefix("worker-handoff:")
        guard let receipt else { return !handoff }
        guard receipt.intentID == intent, receipt.authorizationScope == (handoff ? "worker-handoff" : "scheduled"),
              receipt.target.sessionID.rawValue == worker.tile,
              let plan = receipt.launchPlan, plan.workingDirectory == worker.worktree,
              plan.providerIdentifier == worker.provider, plan.branch == worker.branch else { return true }
        return [.waiting, .sending, .submitted, .unknown].contains(receipt.phase)
    }
}

extension CockpitRootView {
    func launchScheduledWorker(
        _ action: OrchestratorAction, run: ScheduledRun, project: PersistedProject, provider: WorkerProvider,
        accountID: AccountID, support: CockpitScheduledWorkerLaunch.Support,
    ) async throws -> NativeInstructionReceipt {
        // Before the journal claim: an unchecked OpenCode state then refuses retryably here, never
        // after `beginPlannedLaunch`, where a failure would leave the launch unknown.
        await OpenCodeWorkTargets.shared.ensureLoaded(within: OpenCodeWorkTargets.startDeadline)
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: nil, project: project.id)
        let delegation = CockpitScheduledWorkSpecification.delegationID(for: run)
        let record = try await claimScheduledWorker(
            action, run: run, project: project, provider: provider, accountID: accountID,
            support: support, permit: permit,
        )
        let bound = try await CockpitScheduledWorkerLaunch.perform(
            record, journal: .shared,
            prepare: { claimed in
                try requireScheduledWorkerLaunch(
                    claimed.receipt, project: project, provider: provider, run: run, permit: permit,
                )
                try rememberScheduledWorker(claimed.receipt, delegation: delegation, run: run)
            },
            launch: { claimed in
                try await performScheduledWorkerLaunch(
                    claimed, action: action, run: run, project: project, provider: provider, support: support,
                    permit: permit,
                )
            },
        )
        if bound.launchState == .bound {
            try await queueScheduledWorker(bound, project: project, permit: permit)
        }
        return bound
    }

    private func claimScheduledWorker(
        _ action: OrchestratorAction, run: ScheduledRun, project: PersistedProject, provider: WorkerProvider,
        accountID: AccountID, support: CockpitScheduledWorkerLaunch.Support, permit: CockpitGlobalStopPermit,
    ) async throws -> NativeInstructionRecord {
        let delegation = CockpitScheduledWorkSpecification.delegationID(for: run)
        let location = try await support.planWorktree(
            URL(fileURLWithPath: project.canonicalPath), "\(action.role ?? provider.rawValue)-\(delegation)",
        )
        let plan = try await workerLaunchPlan(
            action, project: project, parent: nil, provider: provider, accountID: accountID,
            directory: location.directory, intentID: run.id, branch: location.branch,
        )
        let proposed = try CockpitScheduledWorkerLaunch.record(
            plan: plan, run: run, target: .init(
                sessionID: SessionID(), projectID: project.id, accountID: accountID, threadID: nil,
                engineIdentifier: provider == .claude ? "claude" : "codex", runtimeRevision: nil,
            ),
        )
        try requireScheduledWorkerLaunch(
            proposed.receipt, project: project, provider: provider, run: run, permit: permit,
        )
        return try await NativeInstructionJournal.shared.claim(proposed)
    }

    private func performScheduledWorkerLaunch(
        _ record: NativeInstructionRecord, action: OrchestratorAction, run: ScheduledRun, project: PersistedProject,
        provider: WorkerProvider, support: CockpitScheduledWorkerLaunch.Support, permit: CockpitGlobalStopPermit,
    ) async throws -> NativeInstructionTarget {
        let receipt = record.receipt
        guard let plan = receipt.launchPlan, let branch = plan.branch
        else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        let expected = CockpitScheduledWorkerLaunch.Location(directory: plan.workingDirectory, branch: branch)
        let actual = try await support.createWorktree(
            URL(fileURLWithPath: project.canonicalPath), expected,
            CockpitGlobalStopPolicy.shared.storageAuthorization(permit),
            { try await authorizeScheduledWorkerLaunch(
                receipt, project: project, provider: provider, run: run, permit: permit,
            ) },
        )
        try requireScheduledWorkerLaunch(receipt, project: project, provider: provider, run: run, permit: permit)
        guard actual == expected else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        CockpitWorktrees.remember(actual.directory, projectID: project.id)
        let tile = try await launchWorker(
            provider, project: project, directory: plan.workingDirectory, preferring: nil,
            model: plan.model, reasoning: plan.reasoningEffort, accountID: receipt.target.accountID,
            taskClass: plan.taskClass, reservedSessionID: receipt.target.sessionID,
            placement: plan.placement, permissions: plan.permissions,
            spendingDelegation: CockpitScheduledWorkSpecification.delegationID(for: run),
            authorizeLaunch: {
                try requireScheduledWorkerLaunch(
                    receipt, project: project, provider: provider, run: run, permit: permit, reserving: false,
                )
                try requireWorkerLaunchAuthorization(
                    receipt, project: project, provider: provider, parent: nil, permit: permit,
                )
            },
            authorizeAsyncLaunch: { try await authorizeScheduledWorkerLaunch(
                receipt, project: project, provider: provider, run: run, permit: permit, reserving: false,
            ) },
        )
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard let session = workspaceSessions.first(where: { $0.id == tile }),
              Self.plannedWorkerMatches(receipt, session: session) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        titleWorker(tile, for: action)
        CockpitSessionRoles.shared.set(SessionRole(name: action.role ?? "Worker", color: .green), for: tile)
        return await nativeInstructionTarget(session)
    }

    private func authorizeScheduledWorkerLaunch(
        _ receipt: NativeInstructionReceipt, project: PersistedProject, provider: WorkerProvider,
        run: ScheduledRun, permit: CockpitGlobalStopPermit, reserving: Bool = true,
    ) async throws {
        try requireScheduledWorkerLaunch(
            receipt, project: project, provider: provider, run: run, permit: permit,
            reserving: reserving,
        )
        guard let scheduling = automation?.scheduling else { throw NativeInstructionJournal.Failure.notConfigured }
        try await scheduling.requireRunExecutionAuthorization(run)
        try requireScheduledWorkerLaunch(
            receipt, project: project, provider: provider, run: run, permit: permit,
            reserving: reserving,
        )
    }

    private func requireScheduledWorkerLaunch(
        _ receipt: NativeInstructionReceipt, project: PersistedProject, provider: WorkerProvider,
        run: ScheduledRun, permit: CockpitGlobalStopPermit, reserving: Bool = true,
    ) throws {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: project.id)
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating,
              !CockpitRunningSessionMemory.isOrchestrationPausedByUser, orchestration?.isPaused == false,
              orchestration?.state.settings.mode == .steer,
              Date() <= run.claimedAt.addingTimeInterval(Double(run.actionSnapshot.deliveryWindowSeconds)),
              let plan = receipt.launchPlan, plan.parentSessionID == nil,
              try plan.requestedGoalDigest == (CockpitScheduledWorkerPayload.goalDigest(for: run)),
              receipt.authorizationID == receipt.intentID, receipt.authorizationScope == "scheduled",
              receipt.target.projectID == project.id, plan.providerIdentifier == provider.rawValue,
              try plan.permissions == orchestratorWorkerPermissions(
                  for: project.id, sessionID: receipt.target.sessionID,
                  provider: WorkerProvider.requested(plan.providerIdentifier),
              ),
              projectController.isReachable(project), projectController.listedProjects.contains(project),
              !reserving || reservedWorkerIDIsAvailable(receipt.target.sessionID) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        _ = try selectedWorkerAccount(
            provider, preferring: nil, explicit: receipt.target.accountID, excluding: receipt.target.sessionID,
        )
    }
}
