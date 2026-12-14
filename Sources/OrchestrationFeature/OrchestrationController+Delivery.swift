import CoreDomain
import Foundation

public extension OrchestrationController {
    /// The user's explicit acceptance, optionally with their own answer or instruction instead of
    /// the proposal. It is delivered even if the session moved on since the assessment.
    func accept(_ actionID: UUID, instruction: String? = nil) async {
        guard state.settings.mode == .suggest || state.settings.mode == .steer else { return }
        if let text = instruction?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            changeDecision(actionID) { $0.proposal = String(text.prefix(6000)) }
        }
        await deliver(actionID, generation: generation, userInitiated: true)
    }

    func dismiss(_ actionID: UUID) async {
        guard let index = state.journal.firstIndex(where: { $0.actionID == actionID }),
              state.journal[index].deliveryState == .proposed else { return }
        state.journal[index].deliveryState = .cancelled
        state.journal[index].updatedAt = Date()
        do { try await persist() } catch { fail(error) }
    }

    func setModelStrategy(_ strategy: OrchestrationModelStrategy, taskID: OrchestrationTaskID) async {
        guard let index = state.tasks.firstIndex(where: { $0.id == taskID && !$0.isArchived }) else { return }
        generation += 1
        state.tasks[index].modelStrategy = strategy
        state.settings.policy.version += 1
        invalidatePendingDecisions()
        snapshots[taskID] = nil
        // The user's new strategy is this task's event; a newer policy version alone no longer is.
        dependencyRefreshes.insert(taskID)
        enqueue(taskID)
        scheduleEvaluation()
        do { try await persist() } catch { fail(error) }
    }

    func reassign(_ taskID: OrchestrationTaskID, to context: OrchestrationSessionContext, select: Bool = false) async {
        guard let index = state.tasks.firstIndex(where: { $0.id == taskID && !$0.isArchived }) else { return }
        // Reattaching the same native binding is observation, not a new control generation.
        if state.tasks[index].responsibleSession == context.identity, contexts[context.identity] == context,
           !select || state.settings.selectedSessions.contains(context.identity) {
            return
        }
        let related = state.workPackages.indices.filter { state.workPackages[$0].parentTaskID == taskID }
        // Child sessions belong to the old thread and account; after a move they cannot be read
        // through the new one, so their links are dropped instead of blocking the move.
        if let old = state.tasks[index].responsibleSession, old.accountID != context.identity.accountID
            || old.projectID != context.identity.projectID || old.threadID != context.identity.threadID {
            for packageIndex in related {
                state.workPackages[packageIndex].executions = []
                state.workPackages[packageIndex].activeExecutionThreadID = nil
            }
        }
        let previousState = state
        let previousContexts = contexts
        let previousSnapshots = snapshots
        let previousPending = pending
        let previousGeneration = generation
        applyReassignment(at: index, related: related, to: context, select: select)
        do {
            try await persist()
            startQuotaMonitoring()
            enqueue(taskID)
            scheduleEvaluation()
        } catch {
            restoreAfterFailedSave(previousState)
            contexts = previousContexts
            snapshots = previousSnapshots
            pending = previousPending
            generation = previousGeneration
            fail(error)
        }
    }

    private func applyReassignment(
        at index: Int, related: [Int], to context: OrchestrationSessionContext, select: Bool,
    ) {
        generation += 1
        let wasSelected = state.tasks[index].responsibleSession
            .map { state.settings.selectedSessions.contains($0) } ?? false
        if let old = state.tasks[index].responsibleSession {
            state.settings.selectedSessions.removeAll { $0 == old }
            contexts[old] = nil
            // A native goal lives in its thread. Moving to another thread (e.g. Claude Code,
            // which has no goals) keeps the objective as the task's instruction.
            let source = state.tasks[index].source
            if old.threadID != context.identity.threadID, source.kind == .nativeGoal {
                state.tasks[index].source = .init(kind: .explicitInstruction, reference: "handover", goal: source.goal)
            }
        }
        state.tasks[index].responsibleSession = context.identity
        for packageIndex in related where state.workPackages[packageIndex].kind != .review {
            state.workPackages[packageIndex].owner = context.identity
            for executionIndex in state.workPackages[packageIndex].executions.indices {
                state.workPackages[packageIndex].executions[executionIndex].isFresh = false
            }
        }
        if !state.tasks[index].involvedSessions.contains(context.identity) {
            state.tasks[index].involvedSessions.append(context.identity)
        }
        state.tasks[index].snapshot.isFresh = false
        if wasSelected || select, !state.settings.selectedSessions.contains(context.identity) {
            state.settings.selectedSessions.append(context.identity)
        }
        contexts[context.identity] = context
        snapshots[state.tasks[index].id] = nil
        invalidatePendingDecisions()
    }
}

extension OrchestrationController {
    func deliverPrepared(generation expectedGeneration: Int) async {
        // Steer mode delivers every proposal. Decisions that belong to the user reach them as a
        // question with a fixed reason (credentials, costs, production, irreversible, scope); a word
        // list on the proposal held back routine messages that only mentioned a release.
        let actions = state.journal.filter { $0.deliveryState == .proposed }.map(\.actionID)
        for id in actions {
            guard generation == expectedGeneration, !isPaused else { return }
            await deliver(id, generation: expectedGeneration)
        }
    }

    func deliver(
        _ actionID: UUID, generation expectedGeneration: Int, userInitiated: Bool = false,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async {
        guard let decision = state.journal.first(where: { $0.actionID == actionID }),
              decision.deliveryState == .proposed, decision.actionKind != .quotaPause,
              let task = state.tasks.first(where: { $0.id == decision.taskID && !$0.isArchived }),
              let context = contexts[decision.target], let expected = snapshots[task.id],
              delivering.insert(decision.target).inserted
        else { return }
        defer { delivering.remove(decision.target) }
        do {
            let request = DeliveryRequest(
                decision: decision, task: task, context: context, expected: expected,
                generation: expectedGeneration, userInitiated: userInitiated, authorize: authorize,
            )
            try await performDelivery(request)
        } catch {
            changeDecision(actionID) {
                $0.deliveryState = $0.deliveryState == .sending && !Self.deliveryRefused(error) ? .unknown : .cancelled
                $0.outcome = error.localizedDescription
            }
            notice = error.localizedDescription
        }
        do { try await persist() } catch { fail(error) }
    }

    struct DeliveryRequest: Sendable {
        var decision: OrchestrationDecision
        let task: OrchestrationTask
        let context: OrchestrationSessionContext
        let expected: OrchestrationRuntimeSnapshot
        let generation: Int
        let userInitiated: Bool
        let authorize: (@Sendable () async throws -> Void)?
    }

    private func performDelivery(_ request: DeliveryRequest) async throws {
        var decision = request.decision
        let check = deliveryCheck(request)
        let authorize: @MainActor @Sendable () async throws -> Void = { [self] in
            try await requireRequestAuthorization(request.authorize)
            try check()
        }
        if await !quotaAllows(decision.target.accountID) {
            throw OrchestrationError.quotaRestricted
        }
        try await requireRequestAuthorization(request.authorize)
        try check()
        changeDecision(decision.actionID) { $0.deliveryState = .preparingDelivery }
        try await persist()
        try await authorize()
        try await deliveryPreparation?(request.decision, request.context, authorize, check)
        // Restoring may register a new runtime and invalidate this action. Never retarget it.
        try await authorize()
        let fresh = try await runtime.snapshot(for: request.context)
        guard request.userInitiated || fresh.revision == request.expected.revision else {
            throw OrchestrationError.stale
        }
        try Self.requireAnswerContext(request, fresh: fresh)
        let model = try await allowedModel(for: decision, task: request.task, snapshot: fresh)
        try await validateDelegationModel(decision, snapshot: fresh)
        try check()
        decision.deliveredInstruction = try Self.deliveryInstruction(task: request.task, decision: decision)
        changeDecision(decision.actionID) { [decision] in
            $0.deliveryState = .sending
            $0.deliveredInstruction = decision.deliveredInstruction
        }
        try await persist()
        try check()
        let receipt = try await runtime.deliver(decision, expected: fresh, model: model, authorize: authorize)
        recordReceipt(receipt, decision: decision)
    }

    private static func requireAnswerContext(_ request: DeliveryRequest, fresh: OrchestrationRuntimeSnapshot) throws {
        // A fresh read of the same partial excerpt can still contain an already answered question.
        let currentQuestion = fresh.questionOccurrenceID.map {
            $0 == request.expected.questionOccurrenceID && !fresh.resolvedQuestionOccurrenceIDs.contains($0)
        } ?? false
        guard request.userInitiated || request.decision.actionKind != .answer
            || fresh.itemCoverageComplete != false || currentQuestion else {
            throw OrchestrationCompletionError(
                reason: "ANSWER_CONTEXT_INCOMPLETE: Keine aktuelle offene Frage im unvollständigen Verlauf belegt.",
            )
        }
    }

    private func deliveryCheck(_ request: DeliveryRequest) -> @MainActor @Sendable () throws -> Void {
        { [self] in
            try Task.checkCancellation()
            guard workAllowed() else {
                throw OrchestrationCompletionError(
                    reason: "DELIVERY_STOPPED: Die zentrale Ausführung wurde gestoppt.",
                )
            }
            guard contexts[request.decision.target] == request.context else {
                throw OrchestrationCompletionError(
                    reason: "DELIVERY_CONTEXT_CHANGED: Die ursprüngliche Laufzeit-/CWD-Bindung wurde erneuert.",
                )
            }
            try requirePermission(
                request.decision, task: request.task, generation: request.generation,
                userInitiated: request.userInitiated,
            )
            try holdForUser(request.decision, userInitiated: request.userInitiated)
        }
    }

    func changeDecision(_ id: UUID, update: (inout OrchestrationDecision) -> Void) {
        guard let index = state.journal.firstIndex(where: { $0.actionID == id }) else { return }
        update(&state.journal[index])
        state.journal[index].updatedAt = Date()
    }

    func recordReceipt(_ receipt: OrchestrationDeliveryReceipt, decision: OrchestrationDecision) {
        if let applied = receipt.appliedModel,
           let index = state.tasks.firstIndex(where: { $0.id == decision.taskID }) {
            state.tasks[index].snapshot.model = applied.model
            state.tasks[index].snapshot.reasoningEffort = applied.reasoningEffort
        }
        let now = Date()
        if decision.actionKind != .userReply {
            coordinatorReached[decision.target.sessionID] = now
        }
        if decision.actionKind == .answer {
            coordinatorAnswered[decision.target.sessionID] = now
        }
        let current = state.tasks.first { $0.id == decision.taskID }
        let superseded = current?.isArchived == true || current?.instructionRevision != decision.taskInstructionRevision
        changeDecision(decision.actionID) {
            $0.deliveryState = superseded ? .superseded : .accepted
            $0.appliedModel = receipt.appliedModel
            $0.responseTurnID = receipt.turnID
            let outcome = receipt.outcome
            $0.outcome = superseded ? Self.supersededOutcome(outcome) : outcome
        }
    }

    func allowedModel(
        for decision: OrchestrationDecision, task: OrchestrationTask, snapshot: OrchestrationRuntimeSnapshot,
    ) async throws -> OrchestrationModelSelection? {
        guard decision.actionKind != .delegation, task.modelStrategy.kind == .automatic,
              let model = decision.intendedModel else { return nil }
        guard snapshot.activeTurnID == nil else { return nil }
        let models = try await runtime.models(accountID: decision.target.accountID)
        guard let available = models.first(where: { $0.model == model.model && !$0.hidden }),
              model.reasoningEffort
              .map({ effort in available.reasoningOptions.contains { $0.effort == effort } }) ?? true
        else { throw OrchestrationError.modelUnavailable }
        return model
    }
}
