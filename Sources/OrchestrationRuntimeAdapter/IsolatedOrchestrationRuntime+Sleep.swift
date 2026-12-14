import CodexAPI
import CoreDomain
import OrchestrationFeature

extension IsolatedOrchestrationRuntime: OrchestrationSessionSleeping {
    /// Exact existing runtime only; a missing mapping or changed binding stays unknown.
    public func sleepSession(
        context: OrchestrationSessionContext, completedTurnID: String, expectedGoal: CodexThreadGoalSnapshot?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionSleepOutcome {
        let identity = context.identity
        let key = key(for: identity)
        guard !stopped, let threadID = identity.threadID, let runtime = sessions[key] else {
            throw OrchestrationError.notManaged
        }
        let history = historyAccounts[key] ?? identity.accountID
        let threadKey = ThreadKey(accountID: history, threadID: threadID)
        guard attachedThreads[threadKey] == key else { throw OrchestrationError.notManaged }
        let validate: @Sendable () async throws -> Void = {
            try await authorize()
            try await self.validateSleepRuntime(runtime, key: key, threadKey: threadKey, history: history)
        }
        try await validate()
        let outcome = try await runtime.sleepSession(
            context: context, completedTurnID: completedTurnID, expectedGoal: expectedGoal, authorize: validate,
        )
        try await validate()
        attachedThreads[threadKey] = nil
        if case .ended = outcome {
            sessions[key] = nil
            historyAccounts[key] = nil
            watchers.removeValue(forKey: key)?.cancel()
        }
        return outcome
    }

    private func validateSleepRuntime(
        _ runtime: CodexOrchestrationRuntime, key: SessionKey, threadKey: ThreadKey, history: AccountID,
    ) throws {
        guard !stopped, sessions[key] === runtime, attachedThreads[threadKey] == key,
              (historyAccounts[key] ?? key.accountID) == history else { throw OrchestrationError.stale }
    }
}
