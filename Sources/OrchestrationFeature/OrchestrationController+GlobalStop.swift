import Foundation

public extension OrchestrationController {
    /// Synchronous invalidation precedes the native cancellation await in the composition root.
    func invalidateAllWork() {
        isPaused = true
        generation += 1
        controlGeneration += 1
        evaluationTask?.cancel()
        evaluationTask = nil
        evaluationID = nil
        attentionProbe?.cancel()
        attentionProbe = nil
        stopEvents()
        stopQuotaMonitoring()
        pending.removeAll()
        chatQueue.cancelAll(clearProcessor: true)
    }

    func cancelNativeWorkAfterGlobalStop() async {
        await runtime.cancelEvaluation()
    }
}
