import Foundation

extension OrchestrationController {
    func withinTurnLimit<Value: Sendable>(
        _ limit: Duration?, _ work: @escaping @MainActor () async throws -> Value,
    ) async throws -> Value {
        guard let limit else { return try await work() }
        let call = Task { try await work() }
        let timer = Task { () -> Bool in
            do { try await Task.sleep(for: limit) } catch { return false }
            call.cancel()
            return true
        }
        do {
            let value = try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() }
            timer.cancel()
            return value
        } catch {
            timer.cancel()
            guard await timer.value else { throw error }
            OrchestrationLog.logger.error("coordinator turn exceeded \(limit, privacy: .public); cancelled")
            await runtime.cancelEvaluation()
            throw OrchestrationError.evaluationTimedOut
        }
    }
}
