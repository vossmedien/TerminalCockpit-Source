import CoreDomain
import Foundation

/// Marks the native compaction request, which can incur usage before a chat prompt is sent.
public enum OrchestrationProviderEffect: Sendable, Equatable {
    case none
    case compaction

    @TaskLocal public static var current: Self = .none
}

/// The counter a chat turn stays bound to: the task generation for the user's turns, which may act
/// on the task picture, the control generation (bumped only by pause, stop, failure and settings
/// changes) for agent information. It applies no findings and forwards at most a marked message to
/// a lead, so routine session churn must not discard it (31.10.2026: every message of a managed
/// session ended in NATIVE_REPLY_UNCONFIRMED while the fleet was busy).
@MainActor
final class ChatRunGeneration {
    let value: Int
    let control: Bool
    /// A preflight may compact the native thread before `willDispatch`. Keep that admission for
    /// settlement, while dispatch still takes its own fresh quota reading immediately before the
    /// user's prompt reaches the provider.
    fileprivate(set) var permitsProviderEffect = false

    init(value: Int, control: Bool) {
        self.value = value
        self.control = control
    }
}

enum ChatCallAuthorizationStage: Sendable, Equatable {
    case preparation
    case dispatch
    case settlement
}

extension OrchestrationController {
    static func chatBindsGeneration(_ actions: OrchestratorChatActions) -> Bool {
        actions == .all || actions == .startSession
    }

    func chatRunIsCurrent(_ bound: ChatRunGeneration) -> Bool {
        bound.control ? controlGeneration == bound.value : generation == bound.value
    }

    func authorizeChatCall(
        _ request: QueuedOrchestratorChatRequest, accountID: AccountID, bound: ChatRunGeneration,
        stage: ChatCallAuthorizationStage,
    ) async throws {
        guard chatRunIsCurrent(bound), !Task.isCancelled,
              stage == .settlement || chatTurnMaySettle(request) else { throw CancellationError() }
        // Only a chargeable boundary needs a forced read. A regular preparation pass stays local,
        // while the adapter marks `thread/compact/start` explicitly before it reaches Codex.
        let chargesAccount = stage == .dispatch
            || stage == .preparation && OrchestrationProviderEffect.current == .compaction
        if chargesAccount {
            guard await coordinatorQuotaAllows(accountID) else {
                throw OrchestrationError.quotaRestricted
            }
            bound.permitsProviderEffect = true
        } else if stage == .settlement, !bound.permitsProviderEffect {
            throw CancellationError()
        }
        try await requireRequestAuthorization(request.authorize)
        try verifyChatCanRun(
            accountID: accountID, generation: bound, requiresControlQuota: chargesAccount,
        )
        guard chatQueue.processingRequest?.message.id == request.message.id,
              stage == .settlement || !chatQueue.isUnconfirmed(request) else { throw CancellationError() }
    }

    func verifyChatCanRun(
        accountID: AccountID, generation bound: ChatRunGeneration, requiresControlQuota: Bool = true,
    ) throws {
        guard chatRunIsCurrent(bound), workAllowed(), !Task.isCancelled else { throw CancellationError() }
        if requiresControlQuota, !usesClaudeCoordinator {
            try requireControlQuotaAvailable(accountID)
        }
    }

    func verifyChatTarget(_ request: QueuedOrchestratorChatRequest, replyThreadID: String? = nil) throws {
        guard let target = request.nativeTarget else { return }
        let current = Self.chatBindsGeneration(request.actions)
            ? generation == target.generation : controlGeneration == target.controlGeneration
        guard current, state.settings.enabled,
              state.settings.orchestratorAccountID == target.accountID,
              chatTargetThreadIsCurrent(target, replyThreadID: replyThreadID)
        else { throw CancellationError() }
    }

    /// A local coordinator's chat binds to its provider: the per-run usage thread its first call
    /// records is no change of target (24.10.2026: every agent message ended in TARGET_CHANGED).
    private func chatTargetThreadIsCurrent(_ target: OrchestratorChatTarget, replyThreadID: String?) -> Bool {
        usesClaudeCoordinator ? coordinatorMessageThread == target.threadID
            : state.settings.orchestratorThreadID == (replyThreadID ?? target.threadID)
    }
}
