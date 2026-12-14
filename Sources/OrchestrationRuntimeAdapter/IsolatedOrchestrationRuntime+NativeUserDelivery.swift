import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

private struct NativeUserDeliveryInput {
    let text: String
    let decision: OrchestrationDecision
    let expected: OrchestrationRuntimeSnapshot
    let model: OrchestrationModelSelection?
    let threadID: String
    let lease: CodexOriginalWorkConnection
    let answersBlockedGoal: Bool
    let blockedGoal: ThreadGoal?
}

extension IsolatedOrchestrationRuntime: OrchestrationNativeUserDelivering {
    /// This path uses only a lease returned by `existingNativeWorkConnection`. It intentionally
    /// does not call `runtime(for:)` or `connection(for:)`, both of which may provision a server.
    public func deliverNativeUserInstruction(
        _ decision: OrchestrationDecision,
        expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        let identity = decision.target
        let key = SessionKey(accountID: identity.accountID, sessionID: identity.sessionID)
        let historyAccountID = historyAccounts[key] ?? identity.accountID
        guard decision.actionKind == .userReply, expected.identity == identity,
              let threadID = identity.threadID,
              let lease = try await existingNativeWorkConnection(
                  accountID: identity.accountID, historyAccountID: historyAccountID,
                  threadID: threadID, sessionID: identity.sessionID,
              ), lease.runtimeIdentifier == identity.runtimeIdentifier,
              let text = decision.deliveredInstruction,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw OrchestrationError.notManaged }
        try await lease.validateBinding()
        try await authorize()
        try await lease.validateBinding()
        let goal = try await lease.client.readGoal(threadID: threadID)
        guard goal?.threadId == threadID || goal == nil else { throw OrchestrationError.notManaged }
        try await lease.validateBinding()
        let answersBlockedGoal = try CodexOrchestrationRuntime.requireDeliverableGoal(
            goalStatus: goal?.status.rawValue, decision: decision,
        )
        let input = NativeUserDeliveryInput(
            text: text, decision: decision, expected: expected, model: model, threadID: threadID, lease: lease,
            answersBlockedGoal: answersBlockedGoal, blockedGoal: goal,
        )
        return try await deliver(input, prepareTransport: prepareTransport)
    }

    private func deliver(
        _ input: NativeUserDeliveryInput,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        if let activeTurnID = input.expected.activeTurnID {
            guard input.expected.status == "active" else { throw OrchestrationError.stale }
            try await prepareTransport(.activeTurn(activeTurnID))
            try await input.lease.validateBinding()
            let result = try await input.lease.client.steerTurn(
                threadID: input.threadID, expectedTurnID: activeTurnID, text: input.text,
                clientUserMessageID: input.decision.actionID.uuidString,
            )
            try await input.lease.validateBinding()
            return .init(turnID: result.turnId)
        }
        return try await startTurn(input, prepareTransport: prepareTransport)
    }

    private func startTurn(
        _ input: NativeUserDeliveryInput,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        guard input.expected.status == "idle" else { throw OrchestrationError.stale }
        try await prepareTransport(.newTurn)
        try await input.lease.validateBinding()
        let result = try await input.lease.client.startTurn(.init(
            threadId: input.threadID, input: [.init(text: input.text)], model: input.model?.model,
            effort: input.model?.reasoningEffort, clientUserMessageId: input.decision.actionID.uuidString,
        ))
        try await input.lease.validateBinding()
        try await reactivateAnsweredGoal(
            input.answersBlockedGoal, expected: input.blockedGoal, threadID: input.threadID, lease: input.lease,
        )
        return .init(turnID: result.turn.id)
    }

    private func reactivateAnsweredGoal(
        _ answersBlockedGoal: Bool, expected: ThreadGoal?, threadID: String, lease: CodexOriginalWorkConnection,
    ) async throws {
        guard answersBlockedGoal else { return }
        guard let expected, let current = try await lease.client.readGoal(threadID: threadID),
              sameGoal(current, expected) else { throw OrchestrationError.stale }
        try await lease.validateBinding()
        guard current.status == .blocked else { return }
        guard let restored = try await lease.client.setGoalStatus(
            threadID: threadID, status: .active, origin: .user,
        ), sameGoal(restored, expected), restored.status == .active else { throw OrchestrationError.stale }
        try await lease.validateBinding()
    }

    private func sameGoal(_ lhs: ThreadGoal, _ rhs: ThreadGoal) -> Bool {
        lhs.threadId == rhs.threadId && lhs.createdAt == rhs.createdAt && lhs.objective == rhs.objective
            && lhs.tokenBudget == rhs.tokenBudget
    }
}
