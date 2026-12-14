import CoreDomain
import Foundation

extension OrchestrationController {
    /// Context above this many input tokens in one call makes the next call start fresh.
    static let freshStartContextTokens = 120_000
    /// TC#155c: a Claude coordinator keeps one persistent session, so every call reads its whole context
    /// (cheaply, from the cache). Its summed per-call context may grow to this before a new session starts.
    static let claudeSessionContextTokens = 300_000

    /// The call's model; a derived routine model first reads the Claude login's catalog. Under
    /// automatic choice on Claude an escalated turn's configured model gives way to the register's
    /// (TC#42); routine turns keep their own model.
    func coordinatorModel(escalated: Bool) async -> OrchestrationModelSelection? {
        let settings = state.settings
        if settings.derivesRoutineModel, !escalated {
            coordinatorModelIDs = await runtime.claudeCoordinatorModelIDs()
        }
        let chosen = settings.coordinatorModel(escalated: escalated, catalog: coordinatorModelIDs)
        guard settings.followsModelRegister, escalated, let configured = chosen,
              let registered = await runtime.claudeRegisterCoordinatorModel(configured: configured)
        else { return chosen }
        return registered
    }

    /// Runs one coordinator call on the right model, records what it used and keeps the
    /// failure count that decides the next escalation.
    func runCoordinator(
        _ purpose: OrchestratorCallRecord.Purpose, accountID: AccountID, prompt: String, escalated: Bool,
        reads: OrchestrationCoordinatorReads = .none, chatID: UUID? = nil,
        authorizeAccounting: (@Sendable () async throws -> Void)? = nil,
        authorizeDispatch: (@Sendable () async throws -> Void)? = nil,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await authorize()
        try await bindNativeCoordinatorHistory(accountID: accountID, authorize: authorize)
        let settings = state.settings, evaluationGeneration = generation
        let escalate = escalated || coordinatorFailures >= 2
        let model = await coordinatorModel(escalated: escalate)
        var threadID = purpose == .sessionRequest ? nil : state.settings.orchestratorThreadID
        var fullPrompt = await coordinatorPrompt(prompt)
        if startsFreshCoordinator {
            try await authorize()
            try await runtime.startFreshCoordinatorThread(accountID: accountID, authorize: authorize)
            try await authorize()
            threadID = nil
            fullPrompt += "\n" + OrchestrationPrompt.stateSnapshot(state)
        }
        // TC#155c: names the trigger in the usage line and lets the Claude session start afresh with the snapshot.
        let fresh = startsFreshCoordinator
        fullPrompt += OrchestrationPromptLayout.control(trigger: purpose.rawValue, startsFreshSession: fresh)
        let result: OrchestrationAssessment
        do {
            result = try await evaluateWithContextRecovery(
                accountID: accountID, threadID: threadID, prompt: fullPrompt, model: model, reads: reads,
                chatID: chatID, authorizeDispatch: authorizeDispatch, authorize: authorize,
            )
            try await authorizeResult(result, accounting: authorizeAccounting, publish: authorize)
        } catch {
            await noteCoordinatorFailure(
                error, accountID: accountID, settings: settings, generation: evaluationGeneration,
                chatID: chatID, authorize: authorize,
            )
            throw error
        }
        coordinatorFailures = 0
        startsFreshCoordinator = false
        recordCall(
            result, purpose: purpose, model: result.model ?? model?.model ?? "Standardmodell", escalated: escalate,
        )
        return result
    }

    private func noteCoordinatorFailure(
        _ error: any Error, accountID: AccountID, settings: OrchestrationSettings,
        generation expectedGeneration: Int, chatID: UUID?, authorize: @escaping @Sendable () async throws -> Void,
    ) async {
        // Native thread creation precedes a usable model result. Retain its existing
        // ownership after failure without retrying the request or weakening resume guards.
        try? await reconcileFailedCoordinatorThread(
            after: error, accountID: accountID, settings: settings,
            generation: expectedGeneration, authorize: authorize,
        )
        guard !isPreDispatchRefusal(error, chatID: chatID),
              !(error is CancellationError),
              (error as? OrchestrationError)?.isAvailabilityFailure != true else { return }
        coordinatorFailures += 1
    }

    private func isPreDispatchRefusal(_ error: any Error, chatID: UUID?) -> Bool {
        if (error as? OrchestrationError) == .quotaRestricted {
            return true
        }
        guard let chatID, let request = chatQueue.processingRequest,
              request.message.id == chatID, !request.awaitingNativeReply else { return false }
        return error is OrchestrationCompletionError
    }

    private func authorizeResult(
        _ result: OrchestrationAssessment,
        accounting: (@Sendable () async throws -> Void)?,
        publish: @Sendable () async throws -> Void,
    ) async throws {
        try await accounting?()
        do {
            try await publish()
        } catch {
            if accounting != nil {
                recordLateUsage(result)
            }
            throw error
        }
    }

    private func reconcileFailedCoordinatorThread(
        after error: any Error, accountID: AccountID, settings: OrchestrationSettings,
        generation expectedGeneration: Int,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        guard !(error is CancellationError),
              let threadID = await runtime.currentCoordinatorThreadID(accountID: accountID), !threadID.isEmpty,
              threadID != settings.orchestratorThreadID else { return }
        try await authorize()
        try Task.checkCancellation()
        guard generation == expectedGeneration, state.settings == settings else { throw OrchestrationError.stale }
        state.settings.orchestratorThreadID = threadID
    }

    /// A Claude or OpenCode coordinator keeps no Codex history, and its bookkeeping account may have
    /// no Codex profile at all (24.10.2026: the OpenCode account paused it every 8 minutes).
    private func bindNativeCoordinatorHistory(
        accountID: AccountID, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        guard !usesClaudeCoordinator else { return }
        try await bindCoordinatorHistory(accountID: accountID, authorize: authorize)
        try await authorize()
    }

    /// Catalog reads can create the coordinator connection before its first evaluation.
    func bindCoordinatorHistory(
        accountID: AccountID, authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        let historyAccountID = state.settings.orchestratorHistoryAccountID ?? accountID
        if let binding = runtime as? any OrchestrationCoordinatorHistoryBinding {
            if let authorize {
                try await binding.bindCoordinatorHistory(
                    accountID: accountID, historyAccountID: historyAccountID, authorize: authorize,
                )
            } else {
                try await binding.bindCoordinatorHistory(accountID: accountID, historyAccountID: historyAccountID)
            }
        } else if historyAccountID != accountID {
            throw OrchestrationError.unavailable
        }
    }

    /// Books the call's tokens against its thread and, when its context was large, lets the next
    /// call start fresh.
    private func recordCall(
        _ result: OrchestrationAssessment, purpose: OrchestratorCallRecord.Purpose, model: String, escalated: Bool,
    ) {
        let previousThreadID = state.settings.orchestratorThreadID
        state.settings.orchestratorThreadID = result.threadID
        if let threadTokens = result.tokensUsed {
            state.recordOrchestratorUsage(
                threadID: result.threadID, threadTokens: threadTokens, previousThreadID: previousThreadID,
            )
        }
        let record = state.recordOrchestratorCall(
            threadID: result.threadID, cumulative: result.usage, fallbackTokens: result.tokensUsed,
            purpose: purpose, model: model, escalated: escalated,
        )
        let context = record.usage.input + record.usage.cachedInput + record.usage.cacheWrite
        let claude = state.settings.modelStrategy.selection?.effectiveProvider == .claudeCode
        if context >= (claude ? Self.claudeSessionContextTokens : Self.freshStartContextTokens) {
            startsFreshCoordinator = true
        }
        let used = record.usage.total, cached = record.usage.cachedInput
        OrchestrationLog.logger.notice(
            """
            coordinator \(purpose.rawValue, privacy: .public) \(model, privacy: .public): \(used) (\(cached) cached, \
            \(record.usage.cacheWrite) written, context \(context))
            """,
        )
    }

    /// An expired inbox turn may have reached the provider, but it is no longer a coordinator
    /// success: preserve only the observed consumption without changing thread or escalation state.
    private func recordLateUsage(_ result: OrchestrationAssessment) {
        guard let threadTokens = result.tokensUsed ?? result.usage?.total else { return }
        state.recordOrchestratorUsage(
            threadID: result.threadID, threadTokens: threadTokens,
            previousThreadID: state.settings.orchestratorThreadID,
        )
        // The provider reports a cumulative breakdown. Its consumed share is still
        // accounted for after an expired chat, so the next successful turn starts
        // from that same cumulative value instead of charging it twice.
        if let usage = result.usage {
            var breakdowns = state.orchestratorThreadBreakdown ?? [:]
            breakdowns[result.threadID] = usage
            state.orchestratorThreadBreakdown = breakdowns
        }
    }

    /// The target an agent message binds to. Only a Codex coordinator answers in a native thread that
    /// must be loaded first. A Claude or OpenCode coordinator answers every request in a fresh local
    /// run: its thread ID only keys usage, is empty until the first call and changes with every app
    /// run, so a message binds to the provider instead (24.10.2026: ORCHESTRATOR_THREAD_NOT_LOADED).
    public var coordinatorMessageThread: String? {
        switch state.settings.modelStrategy.selection?.effectiveProvider {
        case .claudeCode: "claude-code-coordinator"
        case .openCode: "opencode-coordinator"
        default: state.settings.orchestratorThreadID
        }
    }

    /// A failed coordinator call counts towards escalation only when the answer was unusable.
    func noteCoordinatorFailure() {
        coordinatorFailures += 1
    }

    /// Escalation means a decision newly opened or the coordinator's own work keeps failing: a
    /// task enters a user decision, or its last two interventions failed. A decision that stays
    /// open for hours is assessed on the stronger model once, when it opens; the coordinator's
    /// summary of it changes every round and must not count as a new decision. The risk of a
    /// goal raises the workers' check depth, not the coordinator's model.
    func needsEscalation(_ taskIDs: [OrchestrationTaskID]) -> Bool {
        var escalates = false
        for id in taskIDs {
            guard let task = state.tasks.first(where: { $0.id == id }) else { continue }
            if Self.waitsForDecision(task) {
                escalates = escalatedDecisions.insert(id).inserted || escalates
            } else {
                escalatedDecisions.remove(id)
            }
            if interventionsFailed(id) {
                escalates = true
            }
        }
        return escalates
    }

    /// A decision the user has answered in the session since does not escalate again, even while
    /// the stored status still names it.
    static func waitsForDecision(_ task: OrchestrationTask) -> Bool {
        task.snapshot.asksUser()
    }

    private func interventionsFailed(_ id: OrchestrationTaskID) -> Bool {
        let resolved = state.journal.filter { $0.taskID == id && $0.deliveryState.isResolved }
            .filter { $0.deliveryState != .notRequested }
        return resolved.count >= 2 && resolved.suffix(2).allSatisfy { $0.deliveryState == .failed }
    }
}
