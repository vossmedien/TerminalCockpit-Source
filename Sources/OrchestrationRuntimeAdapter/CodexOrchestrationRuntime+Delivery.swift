import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

public extension CodexOrchestrationRuntime {
    func deliver(
        _ decision: OrchestrationDecision,
        expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        try await deliver(
            decision, expected: expected, model: model, authorize: authorize, prepareTransport: nil,
        )
    }

    func deliver(
        _ decision: OrchestrationDecision,
        expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        try await deliver(
            decision, expected: expected, model: model, authorize: authorize,
            prepareTransport: prepareTransport,
        )
    }

    func deliver(
        _ decision: OrchestrationDecision,
        expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        authorize: @escaping @Sendable () async throws -> Void,
        prepareTransport: (@Sendable (OrchestrationDeliveryTarget) async throws -> Void)? = nil,
    ) async throws -> OrchestrationDeliveryReceipt {
        guard decision.target == expected.identity,
              let context = attachedContexts[decision.target],
              let threadID = decision.target.threadID,
              let instruction = decision.deliveredInstruction,
              !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              instruction.count <= 32000
        else { throw OrchestrationError.notManaged }
        let selection = try await Self.validated(model, in: models(accountID: decision.target.accountID))
        let connection = try await connection(for: decision.target.accountID)
        guard connection.endpoint.runtimeIdentifier == decision.target.runtimeIdentifier else {
            throw OrchestrationError.permissionChanged
        }
        // Recheck after catalog/connection awaits, immediately before the native write.
        let fresh = try await snapshot(for: context)
        guard fresh.identity == expected.identity, fresh.revision == expected.revision else {
            throw OrchestrationError.stale
        }
        let answersBlockedGoal = try Self.requireDeliverableGoal(fresh, decision: decision)
        let failedTurnRecovery = try await permitsFailureRecovery(fresh, decision: decision, connection: connection)
        try await authorize()
        try Task.checkCancellation()
        if let turnID = fresh.activeTurnID {
            guard fresh.status == "active" else { throw OrchestrationError.stale }
            try await prepareTransport?(.activeTurn(turnID))
            let result = try await connection.client.steerTurn(
                threadID: threadID,
                expectedTurnID: turnID,
                text: instruction,
                clientUserMessageID: decision.actionID.uuidString,
            )
            return OrchestrationDeliveryReceipt(turnID: result.turnId, appliedModel: nil)
        }
        guard fresh.status == "idle" || failedTurnRecovery else { throw OrchestrationError.stale }
        try await prepareTransport?(.newTurn)
        let receipt = try await startDelivery(
            decision, instruction: instruction, threadID: threadID, connection: connection, selection: selection,
        )
        if answersBlockedGoal {
            _ = try? await connection.client.setGoalStatus(threadID: threadID, status: .active, origin: .user)
        }
        return receipt
    }

    private func permitsFailureRecovery(
        _ snapshot: OrchestrationRuntimeSnapshot, decision: OrchestrationDecision, connection: OrchestrationConnection,
    ) async throws -> Bool {
        guard let threadID = snapshot.identity.threadID else { return false }
        return try await Self.permitsFailureRecovery(snapshot, decision: decision, readLatestTurn: {
            try await connection.client.listTurns(
                threadID: threadID, limit: 1, sortDirection: .descending, itemsView: .notLoaded,
            ).data.first
        }, readGoal: { try await connection.client.readGoal(threadID: threadID) })
    }

    internal static func permitsFailureRecovery(
        _ snapshot: OrchestrationRuntimeSnapshot, decision: OrchestrationDecision,
        readLatestTurn: @Sendable () async throws -> TurnRecord?,
        readGoal: @Sendable () async throws -> ThreadGoal?,
    ) async throws -> Bool {
        guard snapshot.status == "systemError", let actionKind = decision.actionKind,
              [.userReply, .answer, .peerInformation].contains(actionKind) else { return false }
        let latest = try await readLatestTurn()
        guard permitsInputAfterFailedTurn(snapshot, actionKind: actionKind, latestTurn: latest)
        else { return false }
        // The terminal-turn read can suspend while the original Goal is paused or replaced.
        // Recheck that native contract before the caller's late STOP/question/transport guards.
        let goal = try await readGoal()
        _ = try requireDeliverableGoal(
            goalStatus: goal?.status.rawValue, decision: decision, nativeGoalCreatedAt: goal?.createdAt,
        )
        guard goal == nil || goal?.threadId == snapshot.identity.threadID,
              goal?.createdAt == snapshot.nativeGoalCreatedAt, goal?.objective == snapshot.goal,
              goal?.status.rawValue == snapshot.goalStatus,
              goal?.tokenBudget == snapshot.nativeGoalUsage?.tokenBudget else { throw OrchestrationError.stale }
        return true
    }

    /// Codex retains systemError until the next turn. Only an authorized input may follow its
    /// freshly read terminal failure; an automatic follow-up is not a provider-error retry.
    static func permitsInputAfterFailedTurn(
        _ snapshot: OrchestrationRuntimeSnapshot, actionKind: OrchestrationActionKind, latestTurn: TurnRecord?,
    ) -> Bool {
        snapshot.status == "systemError" && snapshot.turnListRead && snapshot.activeTurnID == nil
            && snapshot.questionOccurrenceID == nil
            && [.userReply, .answer, .peerInformation].contains(actionKind)
            && latestTurn.map { !$0.id.isEmpty && statusString($0.status) == "failed" } == true
    }

    private func startDelivery(
        _ decision: OrchestrationDecision,
        instruction: String,
        threadID: String,
        connection: OrchestrationConnection,
        selection: OrchestrationModelSelection?,
    ) async throws -> OrchestrationDeliveryReceipt {
        let result = try await connection.client.startTurn(.init(
            threadId: threadID,
            input: [.init(text: instruction)],
            model: selection?.model,
            effort: selection?.reasoningEffort,
            clientUserMessageId: decision.actionID.uuidString,
        ))
        var appliedModel: OrchestrationModelSelection?
        if let selection,
           let metadata = try? await connection.client.readThread(id: threadID, includeTurns: false),
           metadata.thread.model == selection.model {
            appliedModel = .init(model: selection.model, reasoningEffort: metadata.thread.reasoningEffort)
        }
        // A metadata read failure cannot turn an already accepted write into a delivery failure.
        return OrchestrationDeliveryReceipt(turnID: result.turn.id, appliedModel: appliedModel)
    }

    /// A blocked goal waits for an answer from the user or on the user's behalf. Verified peer
    /// information is the sole non-answer exception: it reaches the existing blocked Goal but does
    /// not reactivate it. Every other stopped goal refuses deliveries.
    static func requireDeliverableGoal(
        _ fresh: OrchestrationRuntimeSnapshot, decision: OrchestrationDecision,
    ) throws -> Bool {
        try requireDeliverableGoal(
            goalStatus: fresh.goalStatus, decision: decision, nativeGoalCreatedAt: fresh.nativeGoalCreatedAt,
        )
    }

    /// Shares the stopped-goal rule with transports that read the native Goal directly from an
    /// already-held connection instead of constructing a full coordinator snapshot.
    static func requireDeliverableGoal(
        goalStatus: String?, decision: OrchestrationDecision, nativeGoalCreatedAt: Int64? = nil,
    ) throws -> Bool {
        let answersBlockedGoal = goalStatus == "blocked"
            && [.userReply, .answer].contains(decision.actionKind)
        let deliversPeerInformation = goalStatus == "blocked" && decision.actionKind == .peerInformation
        // Only the strictly authorized handback lane may inform a finite completed Goal.
        // It never changes Goal status; STOP/paused/quota and the caller's late guards still apply.
        let handback = decision.handbackPurpose
        let deliversCompletedHandback = goalStatus == "complete" && decision.actionKind == .peerInformation
            && handback?.isValid == true && handback?.actionID == decision.actionID
            && handback?.target == decision.target && (handback?.recipient == .projectLead
                || handback?.originGoalCreatedAt == nativeGoalCreatedAt)
        if let status = goalStatus, !answersBlockedGoal, !deliversPeerInformation, !deliversCompletedHandback,
           ["paused", "complete", "blocked", "usageLimited", "budgetLimited"].contains(status) {
            throw OrchestrationError.permissionChanged
        }
        return answersBlockedGoal
    }
}
