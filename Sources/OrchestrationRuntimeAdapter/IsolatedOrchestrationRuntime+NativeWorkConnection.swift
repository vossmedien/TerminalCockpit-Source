import CoreDomain
import OrchestrationFeature

public extension IsolatedOrchestrationRuntime {
    /// Selects an existing attached worker only. CLI engines and unloaded runtimes stay unknown.
    func existingNativeWorkConnection(
        accountID: AccountID, historyAccountID: AccountID, threadID: String, sessionID: SessionID? = nil,
    )
        async throws -> CodexOriginalWorkConnection? {
        let threadKey = ThreadKey(accountID: historyAccountID, threadID: threadID)
        guard !stopped, let key = attachedThreads[threadKey], key.accountID == accountID,
              sessionID == nil || key.sessionID == sessionID,
              (historyAccounts[key] ?? accountID) == historyAccountID,
              let runtime = sessions[key],
              let original = try await runtime.existingNativeWorkConnection(accountID: accountID, threadID: threadID),
              original.sessionID == key.sessionID
        else { return nil }
        let validate: @Sendable () async throws -> Void = {
            try await self.validateOriginalWorkRuntime(
                runtime, key: key, threadKey: threadKey, historyAccountID: historyAccountID,
            )
            try await original.validateBinding()
            try await self.validateOriginalWorkRuntime(
                runtime, key: key, threadKey: threadKey, historyAccountID: historyAccountID,
            )
        }
        try validateOriginalWorkRuntime(runtime, key: key, threadKey: threadKey, historyAccountID: historyAccountID)
        return .init(
            client: original.client, sessionID: key.sessionID, runtimeIdentifier: original.runtimeIdentifier,
            validateBinding: validate,
        )
    }

    private func validateOriginalWorkRuntime(
        _ runtime: CodexOrchestrationRuntime, key: SessionKey, threadKey: ThreadKey, historyAccountID: AccountID,
    ) throws {
        guard !stopped, sessions[key] === runtime, attachedThreads[threadKey] == key,
              (historyAccounts[key] ?? key.accountID) == historyAccountID else {
            throw OrchestrationError.notManaged
        }
    }
}
