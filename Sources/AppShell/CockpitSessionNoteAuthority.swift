import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature

/// Current ownership, independent of a worker's reported/blocked state. A report does not
/// prevent its parent from delivering the missing prerequisite for the same assignment.
struct CockpitSessionNoteAuthority: Equatable, Codable {
    let source: SessionGoalBinding
    let sourceHistory: AccountID
    let sourceModel: OrchestrationModelSelection
    let sourcePermissions: SessionPermissionConfiguration
    let sourceMemory: MemoryPackConfiguration
    let target: SessionGoalBinding
    let targetHistory: AccountID
    let targetModel: OrchestrationModelSelection
    let targetPermissions: SessionPermissionConfiguration
    let targetMemory: MemoryPackConfiguration
    let delegationID: String
    let startedAt: Date
    let contract: DelegationContract
    let handoff: WorkerHandoffBinding
    let launchPlan: NativeInstructionLaunchPlan
    let launchReceiptID: UUID
    let launchTurnID: String
    let migratedGoalCreatedAt: Int64?

    @MainActor init(
        source: WorkspaceSession,
        target: WorkspaceSession,
        link: WorkerLink,
        receipt: NativeInstructionReceipt,
        showedEarlier: (AccountID, String) -> Bool = { _, _ in false },
        projectMoves: [SessionProjectMoveReceipt]? = nil,
        migration: ClaudeMigrationReceipt? = nil, migratedGoal: CodexThreadGoalSnapshot? = nil,
        expectedGoalCreatedAt: Int64? = nil,
    ) throws {
        let launchTarget = try Self.launchTarget(
            target, link: link, receipt: receipt, migration: migration,
            goal: migratedGoal, expectedGoalCreatedAt: expectedGoalCreatedAt,
        )
        // A tile the app moved out of its removed folder still answers for the folder it was launched in.
        let launched = try CockpitSessionProjectMoveRouting.launchedBinding(
            launchTarget.withWorkingDirectory(link.launchDirectory(of: launchTarget.path)), receipt: receipt,
            moves: projectMoves, assignmentSHA256: CockpitSessionProjectMoveAssignment.digest(link),
        )
        guard link.parent == source.id,
              link.projectID == launched.projectID,
              receipt.launchPlan.map({ link.worksIn(launched.workingDirectory, launchedAt: $0) }) == true,
              let contract = link.contract, contract.missingFields.isEmpty, let handoff = link.handoff,
              handoff.intentID == "worker-handoff:" + link.delegationID,
              receipt.intentID == handoff.intentID, receipt.target.sessionID == target.id,
              receipt.target.projectID == launched.projectID,
              receipt.target.accountID == launchTarget.effectiveHistoryAccountID,
              receipt.launchState == .bound,
              let nativeTurn = receipt.nativeTurnID,
              !nativeTurn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let thread = launchTarget.threadID, receipt.observedThreadID == thread,
              let plan = receipt.launchPlan, plan.handoffID == handoff.intentID,
              // The launch plan records the selected account. A resumed native thread may
              // still live in its original history account; that identity is captured below.
              Self.launchedByParent(plan, source: source, showedEarlier: showedEarlier),
              plan.workingDirectory == launched.workingDirectory, plan.branch == link.branch,
              plan.providerIdentifier == link.provider,
              let goal = handoff.goal, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: "worker-goal/v1", text: goal)
              == plan.requestedGoalDigest,
              [.accepted, .resultSubmitted, .verified].contains(receipt.phase)
        else { throw OrchestratorMessageError.unavailable }
        self.source = SessionGoalBinding(source); sourceHistory = source.effectiveHistoryAccountID
        sourceModel = .init(model: source.model, reasoningEffort: source.reasoning)
        sourcePermissions = source.permissions; sourceMemory = source.memory
        self.target = SessionGoalBinding(target); targetHistory = target.effectiveHistoryAccountID
        targetModel = .init(model: target.model, reasoningEffort: target.reasoning)
        targetPermissions = target.permissions; targetMemory = target.memory
        delegationID = link.delegationID; startedAt = link.startedAt
        self.contract = contract; self.handoff = handoff; launchPlan = plan
        launchReceiptID = receipt.receiptID; launchTurnID = nativeTurn
        migratedGoalCreatedAt = SessionGoalBinding(launchTarget) == SessionGoalBinding(target)
            ? nil : expectedGoalCreatedAt
    }

    /// The original launch remains immutable. A goal-bound new note bridges a recorded Claude migration;
    /// any caller bridges a switch the Cockpit recorded for this very tile (`switchedLaunchTarget`), also
    /// when an older migration receipt of the tile no longer matches its current binding.
    @MainActor private static func launchTarget(
        _ target: WorkspaceSession, link: WorkerLink, receipt: NativeInstructionReceipt,
        migration: ClaudeMigrationReceipt?, goal: CodexThreadGoalSnapshot?, expectedGoalCreatedAt: Int64?,
    ) throws -> WorkspaceSession {
        if launchMatches(target, receipt: receipt) {
            return target
        }
        if let migration, let migrated = try? migratedLaunchTarget(
            target, link: link, receipt: receipt, migration: migration, goal: goal,
            expectedGoalCreatedAt: expectedGoalCreatedAt,
        ) {
            return migrated
        }
        // A recorded switch on this same tile (limit failover, runtime switch): the delegation stays
        // with the tile; the launch is checked against the binding it was started on.
        guard let switched = switchedLaunchTarget(target, link: link, receipt: receipt) else {
            throw OrchestratorMessageError.unavailable
        }
        return switched
    }

    @MainActor private static func migratedLaunchTarget(
        _ target: WorkspaceSession, link: WorkerLink, receipt: NativeInstructionReceipt,
        migration: ClaudeMigrationReceipt, goal: CodexThreadGoalSnapshot?, expectedGoalCreatedAt: Int64?,
    ) throws -> WorkspaceSession {
        guard migration.attached, !target.isClaudeSession,
              receipt.target.sessionID == target.id, receipt.target.projectID == target.projectID,
              migration.sourceAccountID == receipt.target.accountID,
              migration.sourceThreadID == receipt.observedThreadID,
              migration.targetAccountID == target.accountID,
              migration.targetAccountID == target.effectiveHistoryAccountID,
              migration.targetThreadID == target.threadID,
              let plan = receipt.launchPlan, plan.providerIdentifier == "claude",
              receipt.target.engineIdentifier == "claude", link.provider == "claude",
              plan.workingDirectory == link.launchDirectory(of: target.path),
              link.worksIn(link.launchDirectory(of: target.path), launchedAt: plan),
              plan.permissions == target.permissions,
              let expectedGoalCreatedAt, let goal, goal.createdAt == expectedGoalCreatedAt,
              goal.objective == link.handoff?.goal,
              [.active, .blocked].contains(goal.state)
        else { throw OrchestratorMessageError.unavailable }
        return WorkspaceSession(
            id: target.id, threadID: migration.sourceThreadID, projectID: target.projectID,
            accountID: migration.sourceAccountID, project: target.project, session: target.session,
            account: "Claude", model: plan.model, reasoning: plan.reasoningEffort,
            permissions: target.permissions, memory: target.memory, path: target.path,
            activity: target.activity, transcript: [], provider: .claude,
        )
    }

    @MainActor private static func switchedLaunchTarget(
        _ target: WorkspaceSession, link: WorkerLink, receipt: NativeInstructionReceipt,
    ) -> WorkspaceSession? {
        guard CockpitRootView.continuesLaunch(target, launch: receipt), let thread = receipt.observedThreadID,
              let plan = receipt.launchPlan, receipt.target.projectID == target.projectID,
              plan.workingDirectory == link.launchDirectory(of: target.path),
              link.worksIn(link.launchDirectory(of: target.path), launchedAt: plan) else { return nil }
        let switchedProvider = plan.providerIdentifier.isEmpty
            ? nil : RuntimeProviderID(rawValue: plan.providerIdentifier)
        return WorkspaceSession(
            id: target.id, threadID: thread, projectID: target.projectID, accountID: receipt.target.accountID,
            project: target.project, session: target.session, account: target.account, model: plan.model,
            reasoning: plan.reasoningEffort, permissions: target.permissions, memory: target.memory,
            path: target.path, activity: target.activity, transcript: [], provider: switchedProvider,
        )
    }

    static func launchMatches(_ target: WorkspaceSession, receipt: NativeInstructionReceipt) -> Bool {
        receipt.target.accountID == target.effectiveHistoryAccountID && receipt.observedThreadID == target.threadID
    }

    /// The worker was launched by this tile: under its current account and thread, or, after a
    /// recorded handoff of the same tile (provider or account), under the account and thread it left.
    /// `showedEarlier` is `CockpitRootView.tileShowed` for the source tile. The worker's own account
    /// is the one its delegation selected (bound through the launch receipt): a Claude lead's Codex
    /// worker reported into nothing while this also required the parent's account (13.10.2026).
    static func launchedByParent(
        _ plan: NativeInstructionLaunchPlan, source: WorkspaceSession,
        showedEarlier: (AccountID, String) -> Bool,
    ) -> Bool {
        guard plan.parentSessionID == source.id else { return false }
        if plan.parentAccountID == source.accountID, plan.parentThreadID == source.threadID {
            return true
        }
        guard let account = plan.parentAccountID, let thread = plan.parentThreadID else { return false }
        return showedEarlier(account, thread)
    }

    /// An accepted launch can be older than the bounded projection. Renew its durable
    /// revision after yielding; callers must then recheck the live source and target.
    @MainActor static func requireCurrentLaunch(
        _ receipt: NativeInstructionReceipt, journal: NativeInstructionJournal = .shared,
    ) async throws {
        guard try await journal.lookup(receipt.intentID)?.receipt == receipt else {
            throw OrchestratorMessageError.unavailable
        }
    }

    /// Everything but the parent's own binding: the same worker, delegation, contract and launch.
    @MainActor func sameAssignment(as other: Self, projectMoves: [SessionProjectMoveReceipt]? = nil) -> Bool {
        sameReportAssignment(as: other, projectMoves: projectMoves) && targetModel == other.targetModel
    }

    /// `sameAssignment` without the worker's model. A model is no binding: after a restart a tile shows
    /// its persisted model, which can differ from the one its CLI ran under when the report was
    /// captured (TC#148: worker CA764E5A captured claude-opus-5-5, restored claude-fable-5-2[1m]; its
    /// report waited forever on INPUT_NOT_WANTED). Tile, conversation, rights, memory, contract and
    /// launch still bind the report.
    @MainActor func sameReportAssignment(as other: Self, projectMoves: [SessionProjectMoveReceipt]? = nil) -> Bool {
        CockpitSessionProjectMoveRouting.sameTarget(current: self, original: other, moves: projectMoves)
            && targetHistory == other.targetHistory
            && targetPermissions == other.targetPermissions && targetMemory == other.targetMemory
            && delegationID == other.delegationID && startedAt == other.startedAt && contract == other.contract
            && handoff == other.handoff && launchPlan == other.launchPlan
            && launchReceiptID == other.launchReceiptID && launchTurnID == other.launchTurnID
            && migratedGoalCreatedAt == other.migratedGoalCreatedAt
            && source.sessionID == other.source.sessionID && sourcePermissions == other.sourcePermissions
            && sourceMemory == other.sourceMemory
    }

    func identity() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self).base64EncodedString()
    }
}

extension CockpitRootView {
    func sessionNoteAuthorityIdentityResult(
        _ note: ExternalSessionNote, caller: OrchestratorMessageCaller, target: WorkspaceSession,
    ) async -> Result<String?, Error> {
        do {
            let identity = try await sessionNoteAuthority(note, caller: caller, target: target)?.identity()
            return .success(identity)
        } catch { return .failure(error) }
    }

    func sessionNoteAuthority(
        _ note: ExternalSessionNote, caller: OrchestratorMessageCaller, target: WorkspaceSession,
    ) async throws -> CockpitSessionNoteAuthority? {
        // An external agent's own delegation has no parent tile; its receipt binds the note instead.
        guard let delegation = note.delegationID, caller.isManaged else {
            guard !caller.isManaged else { throw OrchestratorMessageError.unavailable }
            return nil
        }
        // The launch may be older than the journal's bounded in-memory projection. Read only
        // this original intent, then validate every live binding after the await.
        let receipt = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + delegation)?.receipt
        try await CockpitSessionProjectMoveControl.loadProjection()
        guard let callerSessionID = UUID(uuidString: caller.sessionID).map(SessionID.init(rawValue:)),
              let source = windowRegistry.hotSession(for: callerSessionID),
              source.accountID.rawValue.uuidString.lowercased() == caller.accountID,
              source.threadID == caller.threadID, source.path == caller.cwd,
              externalNoteSession(note, caller: caller).map({
                  SessionGoalBinding(target).matches($0)
                      && $0.effectiveHistoryAccountID == target.effectiveHistoryAccountID
              }) == true,
              let link = CockpitWorkerLinks.shared.links[target.id], link.delegationID == delegation,
              let receipt
        else { throw OrchestratorMessageError.unavailable }
        let migrated = !CockpitSessionNoteAuthority.launchMatches(target, receipt: receipt)
        let migration = migrated ? ClaudeMigrationReceipts.load(target.id) : nil
        let goal = migrated ? try await readSessionGoal(target).native : nil
        try await CockpitSessionNoteAuthority.requireCurrentLaunch(receipt)
        // Goal reads yield. Revalidate the exact caller, target, link and original launch
        // before the captured authority can enter the native instruction journal.
        guard let currentSource = windowRegistry.hotSession(for: source.id),
              SessionGoalBinding(source).matches(currentSource),
              source.permissions == currentSource.permissions, source.memory == currentSource.memory,
              source.model == currentSource.model, source.reasoning == currentSource.reasoning,
              source.effectiveHistoryAccountID == currentSource.effectiveHistoryAccountID,
              externalNoteSession(note, caller: caller).map({ SessionGoalBinding(target).matches($0)
                      && target.effectiveHistoryAccountID == $0.effectiveHistoryAccountID
                      && target.permissions == $0.permissions && target.memory == $0.memory
                      && target.model == $0.model && target.reasoning == $0.reasoning }) == true,
              CockpitWorkerLinks.shared.links[target.id] == link,
              !migrated || ClaudeMigrationReceipts.load(target.id) == migration
        else { throw OrchestratorMessageError.unavailable }
        _ = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: source.id, project: source.projectID)
        guard !CockpitManualGoalPauses.holds(source) else { throw SessionInputNotWanted() }
        return try .init(
            source: source, target: target, link: link, receipt: receipt,
            showedEarlier: { Self.tileShowed(source.id, accountID: $0, threadID: $1) },
            migration: migration, migratedGoal: goal, expectedGoalCreatedAt: note.targetGoalCreatedAt,
        )
    }
}
