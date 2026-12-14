import CodexAppServerProtocol

public extension CodexAppServerClient {
    func waitForNotification(
        method: String,
        containing text: String,
        timeout: Duration,
    ) async -> Bool {
        await notificationInbox.wait(method: method, containing: text, timeout: timeout)
    }

    func nextNotification(
        method: String,
        containing text: String,
        timeout: Duration,
    ) async -> AppServerNotification? {
        await notificationInbox.next(method: method, containing: text, timeout: timeout)
    }

    func nextNotification(
        after generation: UInt64,
        method: String,
        containing text: String,
        timeout: Duration,
    ) async -> AppServerNotification? {
        await notificationInbox.next(after: generation, method: method, containing: text, timeout: timeout)
    }

    func nextNotification(
        method: String,
        timeout: Duration,
    ) async -> AppServerNotification? {
        await notificationInbox.nextNew(method: method, timeout: timeout)
    }

    func nextNotification(timeout: Duration) async -> AppServerNotification? {
        await notificationInbox.nextNew(timeout: timeout)
    }

    func notificationInboxState() async -> AppServerNotificationInboxState {
        await notificationInbox.state()
    }

    func acknowledgeNotificationResync(through generation: UInt64) async {
        await notificationInbox.acknowledgeResync(through: generation)
    }

    func reply(
        to request: AppServerNotification,
        result: some Encodable & Sendable,
    ) async throws {
        guard let requestID = request.requestID else { throw CodexAppServerError.notServerRequest }
        try await send(JSONRPCResponse(id: requestID, result: JSONValue.wrapping(result)))
    }

    func replyError(
        to request: AppServerNotification,
        code: Int,
        message: String,
        data: JSONValue? = nil,
    ) async throws {
        guard let requestID = request.requestID else { throw CodexAppServerError.notServerRequest }
        let error = JSONRPCErrorPayload(code: code, message: message, data: data)
        try await send(JSONRPCErrorResponse(id: requestID, error: error))
    }
}
