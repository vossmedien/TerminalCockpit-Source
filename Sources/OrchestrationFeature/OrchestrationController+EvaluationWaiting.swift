import CoreDomain
import Foundation

extension OrchestrationController {
    public func pause() async {
        isPaused = true
        generation += 1
        controlGeneration += 1
        evaluationTask?.cancel()
        evaluationTask = nil
        evaluationID = nil
        stopEvents()
        await runtime.cancelEvaluation()
    }

    public func resume() async {
        guard workAllowed(), state.settings.enabled, state.settings.orchestratorAccountID != nil else { return }
        reconnectRequested = false
        generation += 1
        isPaused = false
        notice = nil
        startEvents()
        enqueueSelected()
        scheduleEvaluation()
    }

    /// Completion wakes every reader; each rechecks the actor-owned flag before claiming a turn.
    func waitForEvaluationToFinish(timeout: Duration? = nil) async -> Bool {
        guard isEvaluating else { return !Task.isCancelled }
        let id = UUID()
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        let timeoutTask = timeout.map { duration in
            Task { @MainActor [weak self] in
                do { try await Task.sleep(for: duration) } catch { return }
                self?.finishEvaluationWaiter(id, completed: false)
            }
        }
        defer { timeoutTask?.cancel() }
        while isEvaluating {
            let completed = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled, deadline.map({ ContinuousClock.now < $0 }) ?? true else {
                        continuation.resume(returning: false)
                        return
                    }
                    guard isEvaluating else { continuation.resume(returning: true); return }
                    evaluationWaiters[id] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finishEvaluationWaiter(id, completed: false) }
            }
            guard completed, !Task.isCancelled else { return false }
        }
        return !Task.isCancelled
    }

    func finishEvaluationWaiters() {
        let waiters = Array(evaluationWaiters.values)
        evaluationWaiters.removeAll()
        waiters.forEach { $0.resume(returning: true) }
    }

    private func finishEvaluationWaiter(_ id: UUID, completed: Bool) {
        evaluationWaiters.removeValue(forKey: id)?.resume(returning: completed)
    }

    /// A native turn can outlive its own receipt. A second durable message must not sit in
    /// sending forever, or be sent after we reported that it had not reached the provider.
    func watchQueuedChat(_ id: UUID, limit: Duration) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard !Task.isCancelled, let self, let request = chatQueue.removeWaitingRequest(id) else { return }
            await replyToEvaluationTimedOutChat(request)
        }
    }

    func replyToEvaluationTimedOutChat(_ request: QueuedOrchestratorChatRequest) async {
        let reply = OrchestrationChatMessage(
            role: .coordinator,
            text: String(
                localized: "Die Anfrage wurde nicht gesendet. Der Orchestrator ist noch beschäftigt.",
                bundle: .main,
            ),
            inReplyTo: request.message.inReplyTo ?? request.message.id,
            outcome: .failed,
            provenance: request.message.provenance,
        )
        appendChat(reply, inferReplyTo: false)
        request.continuation.resume(returning: reply)
        try? await persist()
    }

    /// The provider keeps the serial slot until its call returns. Only settle the durable
    /// receipt, never cancel a different evaluation or retry an unconfirmed request.
    func watchNativeChat(_ request: QueuedOrchestratorChatRequest, limit: Duration) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard !Task.isCancelled, let self, chatQueue.markUnconfirmed(request) else { return }
            guard chatQueue.processingRequest?.awaitingNativeReply == true else {
                await replyToEvaluationTimedOutChat(request)
                return
            }
            notice = String(
                localized: "Die Antwort des Orchestrators steht noch aus. Die Anfrage wird nicht erneut gesendet.",
                bundle: .main,
            )
            request.continuation.resume(returning: nil)
        }
    }

    func chatTurnMaySettle(_ request: QueuedOrchestratorChatRequest) -> Bool {
        chatQueue.processingRequest?.message.id == request.message.id && !chatQueue.isUnconfirmed(request)
    }
}
