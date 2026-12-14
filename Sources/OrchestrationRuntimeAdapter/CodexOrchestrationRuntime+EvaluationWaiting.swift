import Foundation

extension CodexOrchestrationRuntime {
    func waitForEvaluation(
        _ key: EvaluationKey,
        timeout: Duration,
    ) async -> EvaluationCompletion? {
        if let completion = completionCache.removeValue(forKey: key) {
            return completion
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    await self?.expireWaiter(key, id: waiterID)
                }
                evaluationWaiters[key] = EvaluationWaiter(
                    id: waiterID,
                    continuation: continuation,
                    timeout: timeoutTask,
                )
            }
        } onCancel: {
            Task { await self.expireWaiter(key, id: waiterID) }
        }
    }

    func expireWaiter(_ key: EvaluationKey, id: UUID) {
        guard let waiter = evaluationWaiters[key], waiter.id == id else { return }
        evaluationWaiters[key] = nil
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: nil)
    }
}
