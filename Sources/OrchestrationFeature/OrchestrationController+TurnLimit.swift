import Foundation

/// One coordinator call that must not hold the shared coordinator slot for its runtime's full
/// timeout. After a restart a delegation's Claude plan delivered nothing for the evaluator's 600 s
/// read timeout; meanwhile every chat and delegation waited behind it, and the timeout then read
/// as "nicht verbunden" (e1788d5b, 13.10.). Past `limit` the call is cancelled, which terminates
/// a Claude evaluation's process. A deadline is reported separately from a lost connection.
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
