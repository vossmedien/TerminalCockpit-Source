import CoreDomain
import Foundation
import Observation

struct ChatBusyWait {
    var pause: Duration = .seconds(10)
    /// A refusal comes at once; a run stopped after its 600 s limit has already waited.
    var refusalLimit: Duration = .seconds(60)
    var outageNotedAt: Date?
}

@MainActor
@Observable
public final class OrchestrationChatQueue {
    /// Direct chat waits behind an active assessment.
    public internal(set) var isWaitingToAnswerChat = false
    public internal(set) var isAnsweringChat = false
    public internal(set) var queuedChatCount = 0
    public internal(set) var chatStatusStartedAt: Date?

    @ObservationIgnored var chatProcessingTask: Task<Void, Never>?
    @ObservationIgnored var chatProcessorID: UUID?
    /// Advances on a chat cancel: a processor must not publish a late, interrupted result.
    @ObservationIgnored var cancellationGeneration: UInt = 0
    @ObservationIgnored var queuedRequests: [QueuedOrchestratorChatRequest] = []
    @ObservationIgnored var processingRequest: QueuedOrchestratorChatRequest?
    /// A native turn exceeded its request-bound watch. Its continuation was settled as unknown,
    /// but this serial processor still owns the provider call until it actually returns.
    @ObservationIgnored private var unconfirmedRequestID: UUID?
    /// Answered replies with failed actions; transient for the iPhone's immediate receipt read.
    @ObservationIgnored var actionFailedReplyIDs = Set<UUID>()
    @ObservationIgnored var chatBusy = ChatBusyWait()

    static let chatBusyRetries = 6
    /// The user's own message outlasts a restart or a reconnect, on every provider: five minutes, as
    /// long as a command stays valid on its way from the iPhone. It ended `failed` 25 s after an app
    /// start although the coordinator was connecting (31.10.2026, 17:09).
    static let userChatBusyRetries = 30
    /// Once one message waited all that out, the next ones of the same outage only look in: each
    /// holds the queue, the evaluation and a coordinator change behind it.
    static let outageChatBusyRetries = 2
    static let outageWindow: TimeInterval = 5 * 60
    private static let maximumActionFailureReceipts = 20

    public init() {}

    var hasActiveWork: Bool {
        isWaitingToAnswerChat || isAnsweringChat || processingRequest != nil || !queuedRequests.isEmpty
    }

    var isIdleForTransfer: Bool {
        !isAnsweringChat && !isWaitingToAnswerChat && chatProcessingTask == nil
    }

    func hasPending(provenance: OrchestrationChatMessage.Provenance?) -> Bool {
        processingRequest.map { $0.message.provenance == provenance } == true
            || queuedRequests.contains { $0.message.provenance == provenance }
    }

    func isResponding(provenance: OrchestrationChatMessage.Provenance?) -> Bool {
        isAnsweringChat && processingRequest.map { $0.message.provenance == provenance } == true
    }

    func hasRequest(_ id: UUID) -> Bool {
        processingRequest?.message.id == id || queuedRequests.contains { $0.message.id == id }
    }

    func enqueue(_ request: QueuedOrchestratorChatRequest) {
        queuedRequests.append(request)
        queuedChatCount = queuedRequests.count
    }

    func requeueFront(_ request: QueuedOrchestratorChatRequest) {
        queuedRequests.insert(request, at: 0)
        queuedChatCount = queuedRequests.count
    }

    func removeWaitingRequest(_ id: UUID) -> QueuedOrchestratorChatRequest? {
        guard let index = queuedRequests.firstIndex(where: { $0.message.id == id }) else { return nil }
        let request = queuedRequests.remove(at: index)
        queuedChatCount = queuedRequests.count
        return request
    }

    func nextRequest(isTransferringCoordinator: Bool) -> QueuedOrchestratorChatRequest? {
        guard !isTransferringCoordinator, !queuedRequests.isEmpty else { return nil }
        let request = queuedRequests.removeFirst()
        processingRequest = request
        queuedChatCount = queuedRequests.count
        return request
    }

    func beginWaiting() {
        isWaitingToAnswerChat = true
        chatStatusStartedAt = chatStatusStartedAt ?? Date()
    }

    func endWaiting() {
        isWaitingToAnswerChat = false
    }

    func beginAnswering() {
        isAnsweringChat = true
        chatStatusStartedAt = Date()
    }

    func finishCurrentRequest() {
        unconfirmedRequestID = nil
        isAnsweringChat = false
        chatStatusStartedAt = nil
        processingRequest = nil
    }

    func ownsActive(
        _ request: QueuedOrchestratorChatRequest,
        processorID: UUID,
        cancellationGeneration expectedGeneration: UInt,
    ) -> Bool {
        chatProcessorID == processorID
            && cancellationGeneration == expectedGeneration
            && processingRequest?.message.id == request.message.id
    }

    func markUnconfirmed(_ request: QueuedOrchestratorChatRequest) -> Bool {
        guard processingRequest?.message.id == request.message.id,
              unconfirmedRequestID == nil else { return false }
        processingRequest?.schedulingAccess = nil
        unconfirmedRequestID = request.message.id
        return true
    }

    func isUnconfirmed(_ request: QueuedOrchestratorChatRequest) -> Bool {
        unconfirmedRequestID == request.message.id
    }

    func startProcessing(
        workAllowed: Bool,
        isTransferringCoordinator: Bool,
        run: @escaping @MainActor (UUID) async -> Void,
    ) {
        guard workAllowed, chatProcessingTask == nil, !isTransferringCoordinator else { return }
        let processorID = UUID()
        chatProcessorID = processorID
        chatProcessingTask = Task { @MainActor in
            await run(processorID)
        }
    }

    func finishProcessor(id processorID: UUID, onRemaining: () -> Void) {
        guard chatProcessorID == processorID else { return }
        chatProcessingTask = nil
        chatProcessorID = nil
        isWaitingToAnswerChat = false
        isAnsweringChat = false
        chatStatusStartedAt = nil
        if !queuedRequests.isEmpty {
            onRemaining()
        }
    }

    func cancelAll(clearProcessor: Bool) {
        let task = chatProcessingTask
        let queued = queuedRequests
        let processing = processingRequest
        let processingWasUnconfirmed = unconfirmedRequestID != nil
        cancellationGeneration &+= 1
        queuedRequests.removeAll()
        processingRequest = nil
        unconfirmedRequestID = nil
        if clearProcessor {
            chatProcessingTask = nil
            chatProcessorID = nil
        }
        queuedChatCount = 0
        isWaitingToAnswerChat = false
        isAnsweringChat = false
        chatStatusStartedAt = nil
        task?.cancel()
        queued.forEach { $0.continuation.resume(returning: nil) }
        // The request-bound watchdog already settled this continuation as unknown. Its provider call may
        // still be unwinding; cancelling the queue must not resume the same continuation a second time.
        if !processingWasUnconfirmed {
            processing?.continuation.resume(returning: nil)
        }
    }

    func recordActionFailure(_ replyID: UUID) {
        // Read once by the iPhone path right after the reply; bounded for replies nobody reads.
        if actionFailedReplyIDs.count > Self.maximumActionFailureReceipts {
            actionFailedReplyIDs.removeAll()
        }
        actionFailedReplyIDs.insert(replyID)
    }

    /// Whether this failed reply only failed an action (the message arrived and was answered);
    /// asked once, then forgotten.
    public func takeActionFailure(_ replyID: UUID) -> Bool {
        actionFailedReplyIDs.remove(replyID) != nil
    }

    func clearOutageNotice() {
        chatBusy.outageNotedAt = nil
    }

    /// A Claude or OpenCode coordinator answers "unavailable" while a cancelled run ends or its start
    /// is still open. For a chat that was final: an agent's accepted message ended `failed` with
    /// "nicht verbunden" although the next run worked (31.10.2026). The evaluation path retries on its
    /// next pass; a chat has none, so it waits here. The turn's own checks run again on every try.
    func retryingBusyCoordinator<Value>(
        forUser: Bool,
        usesClaudeCoordinator: Bool,
        isTransferringCoordinator: () -> Bool,
        _ run: () async throws -> Value,
    ) async throws -> Value {
        var remaining = busyRetries(forUser: forUser, usesClaudeCoordinator: usesClaudeCoordinator)
        while true {
            let started = ContinuousClock.now
            do {
                let value = try await run()
                chatBusy.outageNotedAt = nil
                return value
            } catch OrchestrationError.unavailable where remaining > 0 && !isTransferringCoordinator()
                && started.duration(to: .now) < chatBusy.refusalLimit {
                if unconfirmedRequestID != nil {
                    throw CancellationError()
                }
                processingRequest?.awaitingNativeReply = false
                remaining -= 1
                try await Task.sleep(for: chatBusy.pause)
            } catch OrchestrationError.unavailable {
                if forUser, remaining == 0 {
                    chatBusy.outageNotedAt = Date()
                }
                throw OrchestrationError.unavailable
            }
        }
    }

    private func busyRetries(forUser: Bool, usesClaudeCoordinator: Bool) -> Int {
        guard forUser else { return usesClaudeCoordinator ? Self.chatBusyRetries : 0 }
        let inOutage = chatBusy.outageNotedAt.map { Date().timeIntervalSince($0) < Self.outageWindow } == true
        return inOutage ? Self.outageChatBusyRetries : Self.userChatBusyRetries
    }
}
