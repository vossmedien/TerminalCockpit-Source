import CodexAPI
import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime: OrchestrationSessionSleeping {
    /// The frontend has already ended under its owner's exclusive lifecycle lease.
    /// Never discovers or constructs another runtime to satisfy an uncertain stop.
    public func sleepSession(
        context: OrchestrationSessionContext, completedTurnID: String, expectedGoal: CodexThreadGoalSnapshot?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionSleepOutcome {
        let identity = context.identity
        let connection = try connectionForSleep(context)
        guard let threadID = identity.threadID else { throw OrchestrationError.notManaged }
        let claim = UUID()
        sleepClaim = claim
        // Invalidate connection/attachment work suspended before this exclusive claim.
        lifecycleGeneration &+= 1
        let contexts = attachedContexts
        let generation = lifecycleGeneration
        defer {
            if sleepClaim == claim {
                sleepClaim = nil
            }
        }
        let validate: @Sendable () async throws -> Void = {
            try await authorize()
            try await self.validateSleepClaim(claim, generation: generation, contexts: contexts, connection: connection)
        }
        try await validate()
        let process = await connection.server.observeExistingProcess()
        try await validate()
        guard process.state == .observed, process.identity != nil,
              process.runtimeIdentifier == identity.runtimeIdentifier else { throw OrchestrationError.stale }
        let loaded = try await loadSnapshot(client: connection.client, identity: identity, threadID: threadID)
        try await validate()
        guard Self.permitsSleep(loaded, context: context, completedTurnID: completedTurnID, goal: expectedGoal)
        else { throw OrchestrationError.stale }
        // Every remaining attached context is an active backend claim, even while its turn is idle.
        if contexts.keys.contains(where: {
            $0 != identity && $0.accountID == identity.accountID && $0.runtimeIdentifier == identity.runtimeIdentifier
        }) {
            attachedContexts[identity] = nil
            return .retainedShared
        }
        guard ownedServers.count == 1, evaluationThreads.isEmpty else { throw OrchestrationError.notManaged }
        try await finishSleep(on: connection, process: process, validate: validate)
        try await authorize()
        guard sleepClaim == claim, isShutDown, ownedServers.isEmpty,
              attachedContexts[identity] == context else { throw OrchestrationError.stale }
        attachedContexts[identity] = nil
        return .ended
    }
}

extension CodexOrchestrationRuntime {
    func authorizeAttachment(_ authorize: @Sendable () async throws -> Void) async throws -> UInt64 {
        guard sleepClaim == nil, !isShutDown else { throw OrchestrationError.unavailable }
        let generation = lifecycleGeneration
        try await authorize()
        guard sleepClaim == nil, !isShutDown, lifecycleGeneration == generation else { throw OrchestrationError.stale }
        return generation
    }

    func installSleepSafeAttachment(
        _ context: OrchestrationSessionContext, generation: UInt64, connection: OrchestrationConnection,
    ) throws -> OrchestrationSessionContext {
        guard sleepClaim == nil, !isShutDown, lifecycleGeneration == generation,
              connections[connection.profile.accountID]?.client === connection.client else {
            throw OrchestrationError.stale
        }
        attachedContexts[context.identity] = context
        return context
    }

    /// Item coverage is not required: the snapshot reads one newest and one oldest item per turn, so
    /// every real turn (at least instruction and answer) reads as partial and no sleep could ever pass.
    /// Idle status, no active turn and the completed newest turn already prove the turn has ended.
    static func permitsSleep(
        _ loaded: LoadedOrchestrationSnapshot, context: OrchestrationSessionContext,
        completedTurnID: String, goal: CodexThreadGoalSnapshot?,
    ) -> Bool {
        guard loaded.thread.id == context.identity.threadID,
              URL(fileURLWithPath: loaded.thread.cwd).standardizedFileURL == context.workingDirectory
              .standardizedFileURL,
              loaded.thread.model == context.model?.model,
              loaded.thread.reasoningEffort == context.model?.reasoningEffort,
              loaded.status == "idle", loaded.activeTurnID == nil,
              let turn = loaded.turns.first, turn.id == completedTurnID, statusString(turn.status) == "completed",
              loaded.goal?.status != .active, loaded.goal?.threadId == context.identity.threadID || loaded.goal == nil,
              let children = loaded.subagents, !children.hasMore,
              children.items.allSatisfy({ ["completed", "errored", "shutdown"].contains($0.status) })
        else { return false }
        guard let native = loaded.goal else { return goal == nil }
        return native.objective == goal?.objective && native.status.rawValue == goal?.state.rawValue
            && native.createdAt == goal?.createdAt && native.tokenBudget == goal?.tokenBudget
    }
}

private extension CodexOrchestrationRuntime {
    func connectionForSleep(_ context: OrchestrationSessionContext) throws -> OrchestrationConnection {
        let identity = context.identity
        guard sleepClaim == nil, !isShutDown, startups.isEmpty, !evaluationInProgress,
              currentEvaluation == nil, compaction == nil, attachedContexts[identity] == context,
              let connection = connections[identity.accountID],
              connection.endpoint.runtimeIdentifier == identity.runtimeIdentifier,
              ownedServers[identity.accountID]?.server === connection.server else { throw OrchestrationError.stale }
        return connection
    }

    func finishSleep(
        on connection: OrchestrationConnection, process: CodexServerProcessObservation,
        validate: @escaping @Sendable () async throws -> Void,
    ) async throws {
        let ended = await connection.server.stopForSleep(expected: process) {
            try await validate()
            return true
        }
        try await validate()
        guard ended else { throw OrchestrationError.unavailable }
        // Only after the actual tree proof do ordinary shutdown/detach semantics retire its client.
        await shutdown()
    }

    func validateSleepClaim(
        _ claim: UUID, generation: UInt64,
        contexts: [OrchestrationSessionIdentity: OrchestrationSessionContext], connection: OrchestrationConnection,
    ) throws {
        guard sleepClaim == claim, !isShutDown, lifecycleGeneration == generation,
              attachedContexts == contexts, startups.isEmpty, !evaluationInProgress,
              currentEvaluation == nil, compaction == nil,
              connections[connection.profile.accountID]?.client === connection.client,
              ownedServers[connection.profile.accountID]?.server === connection.server else {
            throw OrchestrationError.stale
        }
    }
}
