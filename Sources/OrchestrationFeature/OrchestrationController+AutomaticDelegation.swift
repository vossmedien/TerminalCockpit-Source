import CoreDomain
import Foundation

public extension OrchestrationController {
    /// A candidate-bound assessment selects an independent worker from current candidates;
    /// the managed parent and its manually fixed model strategy stay bound to their original task.
    func planAutomaticDelegation(
        _ selection: NewSessionTaskRequest, sessionID: SessionID, sessionTitle: String,
        busyWait: Duration = .seconds(600), turnLimit: Duration? = nil,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionRequestResult {
        let requestID = UUID()
        appendChat(.init(
            id: requestID, role: .user, text: "@\(sessionTitle) möchte abgeben: \(selection.task)",
            isEvent: true, sessionOrigin: sessionTitle, originSessionID: sessionID,
        ))
        try await persist()
        do {
            let start = try await boundSessionStart(
                selection, busyWait: busyWait, turnLimit: turnLimit, authorize: authorize,
            )
            var result = OrchestrationSessionRequestResult(answer: start.text, goal: nil, message: nil)
            let bound = start.bound
            // Keep the worker's task/contract; task-first binding supplies only its admitted configuration.
            var action = start.proposal
            action.provider = bound.provider
            action.account = bound.account
            action.model = bound.model
            action.reasoning = bound.reasoning
            let strategy = state.tasks.last {
                !$0.isArchived && $0.responsibleSession?.sessionID == sessionID
            }?.modelStrategy
            result.actions = Self.workerActions([action], preserving: strategy)
            recordSessionReply(
                result.answer, requestID: requestID, sessionID: sessionID, sessionTitle: sessionTitle, failed: false,
            )
            return result
        } catch {
            recordSessionReply(
                error.localizedDescription, requestID: requestID, sessionID: sessionID,
                sessionTitle: sessionTitle, failed: true,
            )
            throw error
        }
    }
}
