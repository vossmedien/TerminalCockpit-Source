import CodexAppServerProtocol

public extension CodexAppServerClient {
    /// Observes metadata without consuming the existing notification stream or replying to Codex.
    func pendingQuestion(
        threadID: String, turnID: String, kind: AppServerPendingQuestion.Kind,
    ) async -> AppServerPendingQuestion? {
        guard initialized, !stopping, terminalFailure == nil else { return nil }
        return await notificationInbox.pendingQuestion(threadID: threadID, turnID: turnID, kind: kind)
    }

    func resolvedQuestionOccurrenceIDs(threadID: String) async -> [String] {
        guard initialized, !stopping, terminalFailure == nil else { return [] }
        return await notificationInbox.resolvedQuestionOccurrenceIDs(threadID: threadID)
    }
}
