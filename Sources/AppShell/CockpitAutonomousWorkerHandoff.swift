import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionFeature

/// Live authority for one durable handoff. Missing after restart means wait, never permission.
@MainActor
struct CockpitAutonomousWorkerOperation {
    let intentID: String
    let authorize: @MainActor @Sendable () throws -> Void

    func require() throws {
        try authorize()
    }

    var authorizeStorage: @Sendable () throws -> Void {
        let check = authorize
        return {
            if Thread.isMainThread {
                try MainActor.assumeIsolated { try check() }
            } else {
                try DispatchQueue.main.sync { try MainActor.assumeIsolated { try check() } }
            }
        }
    }
}

@MainActor
enum CockpitAutonomousWorkerAuthority {
    private static var operations: [String: CockpitAutonomousWorkerOperation] = [:]

    static func bind(_ operation: CockpitAutonomousWorkerOperation, preservingExisting: Bool = false) throws {
        try operation.require()
        if preservingExisting, let existing = operations[operation.intentID] {
            try existing.require()
            return
        }
        operations = operations.filter { key, _ in
            guard let receipt = NativeInstructionJournal.shared.records[key]?.receipt else { return true }
            return ![.accepted, .resultSubmitted, .verified, .rejected, .failed].contains(receipt.phase)
        }
        guard operations.count < 256 || operations[operation.intentID] != nil else {
            throw OrchestrationError.unavailable
        }
        operations[operation.intentID] = operation
    }

    static func require(_ receipt: NativeInstructionReceipt) throws {
        guard ["autonomous-worker", ProjectLeadAssignment.instructionScope]
            .contains(receipt.authorizationScope ?? "") else { return }
        guard receipt.authorizationID == receipt.intentID,
              let operation = operations[receipt.intentID] else { throw OrchestrationError.unavailable }
        try operation.require()
    }
}

extension CockpitRootView {
    func requireWorkerStartSources(
        _ companion: CockpitCompanionExecution?, autonomous: CockpitAutonomousWorkerOperation?,
    ) throws {
        try companion?.require()
        try autonomous?.require()
    }

    func configureAutonomousWorkerHandoffs() {
        // Writer admission after a restart needs the host's process list before the first delegation.
        CockpitWriterClaimObservation.refreshHostKeys()
        configureNativeInstructionAuthorization(namespace: "autonomous-worker") { receipt in
            do {
                try CockpitAutonomousWorkerAuthority.require(receipt)
                return await authorizeWorkerHandoff(receipt)
            } catch { return .wait("Autonome Startfreigabe fehlt oder ist veraltet; kein Versand.") }
        }
        orchestration?.independentWorkExecutor = { decision, context, authorize in
            try await startAutonomousWorker(decision, context: context, authorize: authorize)
        }
        orchestration?.independentWorkReconciler = { decision in
            try await observeAutonomousWorker(decision)
        }
    }

    func startAutonomousWorker(
        _ decision: OrchestrationDecision, context: OrchestrationSessionContext,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> OrchestrationIndependentWorkReceipt {
        let action = try Self.autonomousWorkerAction(decision)
        guard let intent = decision.independentWork,
              let parent = workspaceSessions.first(where: { $0.id == decision.target.sessionID }),
              Self.autonomousParentMatches(parent, context: context),
              !parent.isClaudeSession else { throw OrchestrationError.notManaged }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let operation = CockpitAutonomousWorkerOperation(intentID: "worker-handoff:" + intent.handoffID) {
            try authorize()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
                  let current = workspaceSessions.first(where: { $0.id == parent.id }),
                  Self.autonomousParentMatches(current, context: context),
                  runtimeStore.runtime(for: current.id)?.lifecycle.isRunning == true,
                  current.permissions == orchestratorWorkerPermissions(
                      for: current.projectID, sessionID: current.id,
                      provider: current.isClaudeSession ? .claude : .codex,
                  ) else {
                throw OrchestrationError.permissionChanged
            }
            try requireAutonomousWorkerCapacity(parent: parent.id, excluding: "worker-handoff:" + intent.handoffID)
            try requireAutonomousWorkerAdmission(
                action,
                parent: parent.id,
                excluding: "worker-handoff:" + intent.handoffID,
            )
        }
        await settleWriterClaimEvidence(action, parent: parent.id, excluding: "worker-handoff:" + intent.handoffID)
        try operation.require()
        try CockpitAutonomousWorkerAuthority.bind(operation)
        _ = try await startWorker(
            action, origin: parent.id, executionAccountID: parent.accountID,
            launchPermit: permit, autonomous: operation,
        )
        try operation.require()
        guard let receipt = try await observeAutonomousWorker(decision) else { throw OrchestrationError.unavailable }
        return receipt
    }

    static func autonomousWorkerAction(_ decision: OrchestrationDecision) throws -> OrchestratorAction {
        guard decision.actionKind == .delegation, let intent = decision.independentWork,
              intent.reviewKey != "unbound", intent.work.isValid,
              let model = decision.delegationModel, let effort = decision.delegationReasoningEffort,
              !model.model.isEmpty, !effort.isEmpty else { throw OrchestrationError.invalidAssessment }
        let work = intent.work
        let draft = NativeInstructionWorkDraft(
            parentTaskID: intent.ownerTaskID, workPackageID: intent.workPackageID,
            title: String(work.goal.prefix(240)), taskInstruction: work.goal,
            sourceReferences: work.sources, writeBoundaries: work.contract.ownedFiles,
            acceptanceCriteria: work.contract.acceptanceCriteria, expectedReturn: work.expectedReturn,
        )
        try draft.validate()
        let goal = try CockpitScheduledWorkerPayload.goal(
            intentID: "worker-handoff:" + intent.handoffID, instruction: work.goal, kind: .autonomous,
        )
        return OrchestratorAction(
            kind: .startSession, project: decision.target.projectID.rawValue.uuidString, provider: "codex",
            task: work.instruction + (goal == work.goal.trimmingCharacters(in: .whitespacesAndNewlines)
                ? "" : "\nVollständiges Ziel dieses Workerauftrags:\n" + work.goal)
                + "\nQuellen: " + work.sources.joined(separator: "; ")
                + "\nRückgabe: " + work.expectedReturn + (work.writes ? "" : "\nNur lesen, nichts ändern."),
            goal: goal, worktree: work.writes, link: decision.target.sessionID.rawValue.uuidString,
            role: draft.title, contract: work.contract, model: model.model, reasoning: effort,
            handoffID: intent.handoffID, workDraft: draft, decisionID: decision.actionID,
        )
    }

    static func autonomousParentMatches(_ parent: WorkspaceSession, context: OrchestrationSessionContext) -> Bool {
        let identity = context.identity
        return parent.id == identity.sessionID && parent.projectID == identity.projectID
            && parent.accountID == identity.accountID && parent.threadID == identity.threadID
            && parent.path == context.workingDirectory.path && parent.permissions == context.permissions
            && parent.model == context.model?.model && parent.reasoning == context.model?.reasoningEffort
    }

    /// Counts real linked sessions and durable unresolved launches, not just native child snapshots.
    func requireAutonomousWorkerCapacity(parent: SessionID, excluding intentID: String) throws {
        guard let orchestration else { throw OrchestrationError.unavailable }
        let limit = orchestration.state.settings.subagentCapacity
        guard limit != nil || orchestration.state.settings.effectiveSpendingMode == .saving else { return }
        var active = Set<SessionID>(), siblings = Set<SessionID>()
        for (id, link) in CockpitWorkerLinks.shared.links
            where !link.reported && runtimeStore.runtime(for: id)?.lifecycle.isRunning == true {
            if link.handoff?.intentID == intentID {
                continue
            }
            active.insert(id)
            if link.parent == parent {
                siblings.insert(id)
            }
        }
        active.formUnion(standaloneWorkerIDs(excluding: intentID))
        for receipt in NativeInstructionJournal.shared.records.values.map(\.receipt) {
            guard let plan = receipt.launchPlan, Self.reservesAutonomousWorkerCapacity(
                receipt, excluding: intentID,
                reported: CockpitWorkerLinks.shared.links[receipt.target.sessionID]?.reported == true,
                running: runtimeStore.runtime(for: receipt.target.sessionID)?.lifecycle.isRunning == true,
            ) else { continue }
            active.insert(receipt.target.sessionID)
            if plan.parentSessionID == parent {
                siblings.insert(receipt.target.sessionID)
            }
        }
        let children = orchestration.state.tasks.first { $0.responsibleSession?.sessionID == parent }?
            .snapshot.subagents?.items.count { $0.status == "active" } ?? 0
        let occupied = active.count + orchestration.activeSubagentCount
        try requireSavingModeWorkerCapacity(parent: parent, occupied: occupied)
        try Self.requireAvailableWorkerCapacity(
            globalOccupied: occupied,
            globalLimit: limit, parentOccupied: siblings.count + children,
        )
    }

    private func standaloneWorkerIDs(excluding intentID: String) -> Set<SessionID> {
        var active = Set<SessionID>()
        for (delegation, worker) in CockpitOrchestratorWorkers.all() {
            guard worker.isStartedByOrchestrator, let tile = worker.tile else { continue }
            let id = SessionID(rawValue: tile)
            if "worker-handoff:" + delegation != intentID, runtimeStore.runtime(for: id)?.lifecycle.isRunning == true {
                active.insert(id)
            }
        }
        return active
    }

    /// Rechecked by the same live authority at native launch/input, after asynchronous directory preparation.
    func requireAutonomousWorkerAdmission(
        _ action: OrchestratorAction, parent: SessionID, excluding intentID: String,
    ) throws {
        guard action.worktree == true, let contract = action.contract,
              let project = action.project.flatMap(UUID.init(uuidString:)) else { return }
        let projectID = ProjectID(rawValue: project)
        let writers = activeOverlapWriters(in: projectID, excluding: intentID, parent: parent)
        switch WorkerAdmission.evaluate(
            ownedFiles: contract.ownedFiles, inWorktree: true, running: writers,
            allowOverlap: action.allowOverlap, ticket: Self.boundBoardTicketNumber,
        ) {
        case .allowed, .needsWorktree:
            break
        case let .wait(error):
            // An old claim whose process evidence is still being read: deferred, neither refused nor granted.
            if CockpitWriterClaimObservation.evidencePending {
                throw OrchestrationError.unavailable
            }
            throw error
        case let .refuse(other, files):
            if CockpitWriterClaimObservation.evidencePending {
                throw OrchestrationError.unavailable
            }
            throw overlapRejection(other, files, writers: writers, project: projectID)
        }
    }

    /// Live and launch claims other than this intent's own, by the same rule as `writers`: only a claim of
    /// the same parent is its own; a reserved placeholder and another lead's same-named claim still block.
    static func autonomousWriters(
        live: [WorkerAdmission.Running], launches: [WorkerAdmission.Running],
        launchParent: (String) -> SessionID?, parent: SessionID, excluding intentID: String,
        ended: (String) -> Bool,
    ) -> [WorkerAdmission.Running] {
        let delegation = intentID.hasPrefix("worker-handoff:")
            ? String(intentID.dropFirst("worker-handoff:".count)) : intentID
        let launches = launches.map { claim in
            var claim = claim
            claim.parent = launchParent(claim.delegationID)
            return claim
        }
        return writers(live, excluding: delegation, parent: parent)
            + writers(launches, excluding: delegation, parent: parent).filter { !ended($0.delegationID) }
    }

    /// Asks admission once so it names the claims' process scopes, then waits for their read: the start
    /// itself must not fail on evidence that only had not been read yet.
    private func settleWriterClaimEvidence(
        _ action: OrchestratorAction, parent: SessionID, excluding intentID: String,
    ) async {
        for _ in 0 ..< 3 {
            _ = try? requireAutonomousWorkerAdmission(action, parent: parent, excluding: intentID)
            guard CockpitWriterClaimObservation.evidencePending else { return }
            await CockpitWriterClaimObservation.awaitRead()
        }
    }

    /// No start, dispatch, Goal creation, or retry. Read success is attributable to this exact target.
    private func observeAutonomousWorker(_ decision: OrchestrationDecision) async throws
        -> OrchestrationIndependentWorkReceipt? {
        guard let intent = decision.independentWork,
              let record = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + intent.handoffID)
        else { return nil }
        let receipt = record.receipt
        let action = try Self.autonomousWorkerAction(decision)
        guard try receipt.launchPlan?.contractDigest == (Self.workerContractDigest(action)) else {
            throw OrchestrationError.invalidAssessment
        }
        guard let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              Self.plannedWorkerMatches(receipt, session: session), receipt.launchState == .bound,
              let threadID = receipt.observedThreadID, session.threadID == threadID,
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let sessionCommands else { return .init(nativeInstruction: receipt) }
        let processID = runtime.lifecycle.processIdentifier
        let goal = try await sessionCommands.readThreadGoal(accountID: session.accountID, threadID: threadID)
        guard runtimeStore.runtime(for: session.id) === runtime, runtime.lifecycle.isRunning,
              runtime.lifecycle.processIdentifier == processID,
              workspaceSessions.contains(where: { Self.plannedWorkerMatches(receipt, session: $0) }),
              goal?.objective == normalizedWorkerGoal(action.goal),
              let fresh = try await NativeInstructionJournal.shared.lookup(receipt.intentID),
              fresh.receipt.receiptID == receipt.receiptID, fresh.receipt.payloadDigest == receipt.payloadDigest,
              fresh.receipt.observedThreadID == threadID else { return .init(nativeInstruction: receipt) }
        _ = await bindScheduledInstructionWork(fresh)
        return .init(
            nativeInstruction: fresh.receipt, matchingGoalCreatedAt: goal?.createdAt,
            matchingGoalStatus: goal?.state.rawValue,
        )
    }
}
