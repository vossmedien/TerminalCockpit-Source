import CoreDomain
import Foundation

extension OrchestrationController {
    static let chatBusyRetries = OrchestrationChatQueue.chatBusyRetries
    static let userChatBusyRetries = OrchestrationChatQueue.userChatBusyRetries
    static let outageChatBusyRetries = OrchestrationChatQueue.outageChatBusyRetries
    static let outageWindow = OrchestrationChatQueue.outageWindow

    var chatCancellationGeneration: UInt {
        get { chatQueue.cancellationGeneration }
        set { chatQueue.cancellationGeneration = newValue }
    }

    var chatBusy: ChatBusyWait {
        get { chatQueue.chatBusy }
        set { chatQueue.chatBusy = newValue }
    }

    func retryingBusyCoordinator<Value>(forUser: Bool, _ run: () async throws -> Value) async throws -> Value {
        try await chatQueue.retryingBusyCoordinator(
            forUser: forUser,
            usesClaudeCoordinator: usesClaudeCoordinator,
            isTransferringCoordinator: { [weak self] in self?.isTransferringCoordinator ?? true },
            run,
        )
    }

    func replyOrEnqueueChatRequest(
        _ message: OrchestrationChatMessage, text: String, nativeTarget: OrchestratorChatTarget?,
        actions: OrchestratorChatActions, userQuestion: Bool = false, authorize: (@Sendable () async throws -> Void)?,
        executeActions: (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)?,
        agentTargets: String? = nil,
        evaluationWaitLimit: Duration? = nil,
    ) async -> OrchestrationChatMessage? {
        if let reply = await immediateChatReply(
            message, text: text, actions: actions, authorize: authorize, executeActions: executeActions,
        ) {
            return reply
        }
        return await enqueueChatRequest(
            message, nativeTarget: nativeTarget, actions: actions, userQuestion: userQuestion,
            authorize: authorize, executeActions: executeActions, agentTargets: agentTargets,
            evaluationWaitLimit: evaluationWaitLimit,
        )
    }

    func enqueueChatRequest(
        _ message: OrchestrationChatMessage, nativeTarget: OrchestratorChatTarget?,
        actions: OrchestratorChatActions, userQuestion: Bool = false,
        authorize: (@Sendable () async throws -> Void)?,
        executeActions: (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)?,
        agentTargets: String? = nil,
        evaluationWaitLimit: Duration? = nil,
    ) async -> OrchestrationChatMessage? {
        let waiting = evaluationWaitLimit.map { watchQueuedChat(message.id, limit: $0) }
        defer { waiting?.cancel() }
        return await withCheckedContinuation { continuation in
            chatQueue.enqueue(.init(
                message: message, nativeTarget: nativeTarget, actions: actions, authorize: authorize,
                executeActions: executeActions, evaluationWaitLimit: evaluationWaitLimit,
                continuation: continuation, userQuestion: userQuestion, agentTargets: agentTargets,
            ))
            scheduleChatProcessing()
        }
    }

    func chatRequestFitsStoredScope(
        _ text: String, actions: OrchestratorChatActions,
        provenance: OrchestrationChatMessage.Provenance?,
        authorize: (@Sendable () async throws -> Void)?,
        executeActions: (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)?,
    ) -> Bool {
        guard actions == .all, provenance == nil, authorize == nil, executeActions == nil,
              text.hasPrefix(OrchestratorActions.blockStart),
              text.count > OrchestrationChatMessage.maximumTextLength else { return true }
        notice = "Chat-Auftrag überschreitet den vollständig gespeicherten Umfang."
        return false
    }

    func processQueuedChat(id processorID: UUID) async {
        defer { finishChatProcessor(id: processorID) }
        while let request = chatQueue.nextRequest(isTransferringCoordinator: isTransferringCoordinator) {
            guard !Task.isCancelled else { return }
            if isEvaluating {
                chatQueue.beginWaiting()
            }
            guard await waitForEvaluationToFinish(timeout: request.evaluationWaitLimit) else {
                guard !Task.isCancelled, request.evaluationWaitLimit != nil else { return }
                chatQueue.endWaiting()
                chatQueue.finishCurrentRequest()
                await replyToEvaluationTimedOutChat(request)
                continue
            }
            chatQueue.endWaiting()
            guard let accountID = state.settings.orchestratorAccountID, state.settings.enabled else {
                await replyToUnavailableChat(request)
                continue
            }
            await answerQueuedChat(request, accountID: accountID, processorID: processorID)
            if Task.isCancelled {
                return
            }
        }
    }

    private func replyToUnavailableChat(_ request: QueuedOrchestratorChatRequest) async {
        let reply = OrchestrationChatMessage(
            role: .coordinator,
            text: String(localized: "Die Orchestrierung ist nicht aktiviert oder hat keinen Account.", bundle: .main),
            inReplyTo: request.message.inReplyTo ?? request.message.id,
            outcome: .failed,
            provenance: request.message.provenance,
        )
        appendChat(reply, inferReplyTo: false)
        request.continuation.resume(returning: reply)
        chatQueue.finishCurrentRequest()
        try? await persist()
    }

    /// Persisted user campaigns can bypass a busy native evaluation; other chats keep their queue.
    func immediateChatReply(
        _ message: OrchestrationChatMessage, text: String, actions: OrchestratorChatActions,
        authorize: (@Sendable () async throws -> Void)?,
        executeActions: (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)?,
    ) async -> OrchestrationChatMessage? {
        if authorize == nil, executeActions == nil,
           let reply = await migrationChatReply(message, text: text, actions: actions) {
            return reply
        }
        guard !isTransferringCoordinator,
              state.settings.enabled, state.settings.orchestratorAccountID != nil else { return nil }
        do {
            return try await directProjectCampaignReply(
                message, text: text, actions: actions, authorize: authorize,
                executeActions: executeActions,
            )
        } catch {
            return await failedDirectChatReply(message, error: error)
        }
    }

    private func failedDirectChatReply(_ message: OrchestrationChatMessage, error: Error) async
        -> OrchestrationChatMessage {
        let reply = OrchestrationChatMessage(
            role: .coordinator, text: error.localizedDescription,
            inReplyTo: message.inReplyTo ?? message.id, outcome: .failed,
        )
        appendChat(reply, inferReplyTo: false)
        try? await persist()
        return reply
    }

    private func answerQueuedChat(
        _ request: QueuedOrchestratorChatRequest,
        accountID: AccountID,
        processorID: UUID,
    ) async {
        let expectedGeneration = generation
        let cancellationGeneration = chatQueue.cancellationGeneration
        isEvaluating = true
        chatQueue.beginAnswering()
        let result: Result<OrchestrationChatMessage, Error>
        do {
            result = try await .success(chatReply(
                for: request, accountID: accountID, expectedGeneration: expectedGeneration,
            ))
        } catch {
            result = .failure(error)
        }
        guard chatQueue.ownsActive(
            request, processorID: processorID, cancellationGeneration: cancellationGeneration,
        ) else {
            return finishInterruptedChat(processorID: processorID, cancellationGeneration: cancellationGeneration)
        }
        if !chatQueue.isUnconfirmed(request) {
            switch result {
            case let .success(reply): request.continuation.resume(returning: reply)
            case .failure(is CancellationError):
                finishCancelledChat(
                    request, processorID: processorID,
                    expectedGeneration: expectedGeneration, cancellationGeneration: cancellationGeneration,
                )
            case let .failure(error): recordFailedQueuedChat(request, error: error)
            }
        }
        finishCurrentChatRequest(processorID: processorID, cancellationGeneration: cancellationGeneration)
        try? await persist()
    }

    private func chatReply(
        for request: QueuedOrchestratorChatRequest,
        accountID: AccountID,
        expectedGeneration: Int,
    ) async throws -> OrchestrationChatMessage {
        if let direct = try await directProjectCampaignReply(
            request.message, text: request.message.text, actions: request.actions,
            authorize: request.authorize, executeActions: request.executeActions,
        ) {
            return direct
        }
        return try await assessForChat(accountID: accountID, generation: expectedGeneration, request: request)
    }

    private func recordFailedQueuedChat(_ request: QueuedOrchestratorChatRequest, error: Error) {
        let rejection = preDispatchRejectionBinding(for: request)
        let reply = OrchestrationChatMessage(
            role: .coordinator, text: error.localizedDescription,
            inReplyTo: request.message.inReplyTo ?? request.message.id,
            outcome: .failed, provenance: request.message.provenance,
            nativeReplyBinding: rejection, preDispatchRejected: rejection == nil ? nil : true,
        )
        appendChat(reply, inferReplyTo: false)
        request.continuation.resume(returning: reply)
    }

    private func preDispatchRejectionBinding(
        for request: QueuedOrchestratorChatRequest,
    ) -> OrchestrationChatMessage.NativeReplyBinding? {
        guard let active = chatQueue.processingRequest, active.message.id == request.message.id,
              !active.awaitingNativeReply, let target = active.nativeTarget,
              let accountID = target.accountID, let threadID = target.threadID else { return nil }
        return .init(accountID: accountID, requestThreadID: threadID, threadID: threadID)
    }

    private func finishCancelledChat(
        _ request: QueuedOrchestratorChatRequest,
        processorID: UUID,
        expectedGeneration: Int,
        cancellationGeneration: UInt,
    ) {
        guard chatQueue.chatProcessorID == processorID,
              chatQueue.cancellationGeneration == cancellationGeneration else { return }
        if generation != expectedGeneration, request.nativeTarget == nil {
            chatQueue.requeueFront(request)
        } else {
            request.continuation.resume(returning: nil)
        }
    }

    private func finishInterruptedChat(processorID: UUID, cancellationGeneration: UInt) {
        guard chatQueue.chatProcessorID == processorID else { return }
        isEvaluating = false
        if chatQueue.cancellationGeneration == cancellationGeneration {
            chatQueue.finishCurrentRequest()
        }
    }

    private func finishCurrentChatRequest(processorID: UUID, cancellationGeneration: UInt) {
        guard chatQueue.chatProcessorID == processorID else { return }
        isEvaluating = false
        if chatQueue.cancellationGeneration == cancellationGeneration {
            chatQueue.finishCurrentRequest()
        }
    }

    private func finishChatProcessor(id processorID: UUID) {
        chatQueue.finishProcessor(id: processorID) {
            scheduleChatProcessing()
        }
    }
}
