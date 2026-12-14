import CoreDomain
import Foundation

extension OrchestrationController {
    /// A smaller model may be unable even to compact an inherited coordinator conversation.
    /// Keep that native thread intact and continue once with the current goals, chat and journal
    /// already present in the normal prompt. Never retry quota, permission or transport failures.
    func evaluateWithContextRecovery(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?, reads: OrchestrationCoordinatorReads = .none,
        chatID: UUID? = nil,
        authorizeDispatch: (@Sendable () async throws -> Void)? = nil,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        let permissions = state.settings.coordinatorPermissions
        // These configure the Codex coordinator thread through its account's Codex profile; a
        // Claude or OpenCode coordinator runs without tools, and its account may have no such profile.
        if !usesClaudeCoordinator {
            try await runtime.configureCoordinatorPermissions(
                accountID: accountID, to: permissions ?? .restrictiveFallback, authorize: authorize,
            )
        }
        guard state.settings.coordinatorPermissions == permissions else { throw OrchestrationError.stale }
        let willDispatch: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            if let authorizeDispatch {
                try await authorizeDispatch()
            }
            try await markChatTurnDispatched(chatID)
        }
        do {
            return try await runtime.evaluate(
                accountID: accountID, threadID: threadID, prompt: prompt, model: model, reads: reads,
                authorize: authorize, willDispatch: willDispatch,
            )
        } catch OrchestrationError.contextWindowExceeded {
            let owned = await runtime.currentCoordinatorThreadID(accountID: accountID)
            guard let threadID = threadID ?? owned else { throw OrchestrationError.contextWindowExceeded }
            try await authorize()
            try await runtime.startFreshCoordinatorThread(accountID: accountID, authorize: authorize)
            startsFreshCoordinator = true
            let handoff = "\nDer vollständige bisherige Koordinatorverlauf bleibt im nativen Thread "
                + threadID + " erhalten. Setze die übergebenen Aufgaben und offenen Entscheidungen fort.\n"
                + OrchestrationPrompt.stateSnapshot(state)
            return try await runtime.evaluate(
                accountID: accountID, threadID: nil, prompt: prompt + handoff, model: model, reads: reads,
                authorize: authorize, willDispatch: willDispatch,
            )
        }
    }

    private func markChatTurnDispatched(_ chatID: UUID?) throws {
        guard let chatID else { return }
        guard let request = chatQueue.processingRequest, request.message.id == chatID,
              chatTurnMaySettle(request) else { throw CancellationError() }
        chatQueue.processingRequest?.awaitingNativeReply = true
    }
}
