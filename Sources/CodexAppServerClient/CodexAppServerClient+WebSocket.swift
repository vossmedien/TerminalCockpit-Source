import CodexAppServerProtocol
import Foundation

public extension CodexAppServerClient {
    static func connectRemote(
        endpoint: URL,
        bearerToken: String,
        clientInfo: AppServerClientInfo,
        capabilities: InitializeCapabilities = .init(),
        maximumFrameBytes: Int = CodexAppServerClient.defaultMaximumFrameBytes,
    ) async throws -> CodexAppServerClient {
        try validateRemote(endpoint: endpoint, bearerToken: bearerToken)
        guard maximumFrameBytes > 0 else { throw CodexAppServerError.invalidRemoteEndpoint }
        let client = CodexAppServerClient(remoteMaximumFrameBytes: maximumFrameBytes)
        do {
            try await client.openRemote(
                endpoint: endpoint,
                bearerToken: bearerToken,
                clientInfo: clientInfo,
                capabilities: capabilities,
            )
            return client
        } catch {
            await client.stop()
            throw error
        }
    }

    private static func validateRemote(endpoint: URL, bearerToken: String) throws {
        guard endpoint.scheme?.lowercased() == "ws",
              endpoint.host == "127.0.0.1",
              endpoint.port != nil,
              endpoint.user == nil,
              endpoint.password == nil,
              endpoint.fragment == nil
        else { throw CodexAppServerError.invalidRemoteEndpoint }
        guard !bearerToken.isEmpty,
              bearerToken.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              bearerToken.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw CodexAppServerError.invalidBearerToken }
    }
}

extension CodexAppServerClient {
    func openRemote(
        endpoint: URL,
        bearerToken: String,
        clientInfo: AppServerClientInfo,
        capabilities: InitializeCapabilities,
    ) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.connectionProxyDictionary = [
            "HTTPEnable": false,
            "HTTPSEnable": false,
            "SOCKSEnable": false,
        ]
        let session = URLSession(
            configuration: configuration,
            delegate: AppServerNoRedirectDelegate(),
            delegateQueue: nil,
        )
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = maximumFrameBytes
        webSocketSession = session
        webSocketTask = task
        webSocketWriter = AppServerWebSocketWriter(task: task)
        task.resume()
        installRemoteReader(task)
        try await initializeConnection(clientInfo: clientInfo, capabilities: capabilities)
    }

    func installRemoteReader(_ task: URLSessionWebSocketTask) {
        webSocketReceiveTask = Task { [weak self, task] in
            do {
                // Abfrageschleife: blockierendes Lesen am WebSocket, kein Polling; Grenze ist das Verbindungsende.
                while !Task.isCancelled {
                    let message = try await task.receive()
                    guard await self?.consumeRemote(message) == true else { return }
                }
            } catch {
                await self?.remoteReceiveFailed()
            }
        }
    }

    func consumeRemote(_ message: URLSessionWebSocketTask.Message) async -> Bool {
        guard !stopping, terminalFailure == nil else { return false }
        let data: Data = switch message {
        case let .data(data): data
        case let .string(text): Data(text.utf8)
        @unknown default:
            Data()
        }
        guard !data.isEmpty else {
            await invalidateTransport(with: .invalidMessage("empty_websocket_message"))
            return false
        }
        guard data.count <= maximumFrameBytes else {
            await invalidateTransport(with: .frameTooLarge(
                maximumBytes: maximumFrameBytes,
                observedBytes: data.count,
            ))
            return false
        }
        return await handle(data)
    }

    func remoteReceiveFailed() async {
        guard !stopping, terminalFailure == nil else { return }
        await invalidateTransport(with: .webSocketConnectionFailed)
    }

    func shutdownRemoteTransport() {
        webSocketReceiveTask?.cancel()
        webSocketReceiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        webSocketWriter = nil
        webSocketSession?.invalidateAndCancel()
        webSocketSession = nil
    }
}

actor AppServerWebSocketWriter {
    private static let capacity = 64
    private static let maximumSendDuration: Duration = .seconds(10)

    private let task: URLSessionWebSocketTask
    private var tail: Task<Void, any Error>?
    private var queued = 0

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(
        _ data: Data, timeout: Duration, authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        guard queued < Self.capacity else {
            throw AppServerAuthorizationFailure(underlying: CodexAppServerError.webSocketSendQueueFull)
        }
        let previous = tail
        let task = task
        let operation = Task {
            try await Self.send(
                data,
                after: previous,
                over: task,
                timeout: min(timeout, Self.maximumSendDuration), authorize: authorize,
            )
        }
        tail = operation
        queued += 1
        defer { queued -= 1 }
        try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    private static func send(
        _ data: Data,
        after previous: Task<Void, any Error>?,
        over task: URLSessionWebSocketTask,
        timeout: Duration, authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        let boundary = AppServerWebSocketSendBoundary()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                if let previous {
                    _ = try? await previous.value
                }
                try Task.checkCancellation()
                guard let message = String(data: data, encoding: .utf8) else {
                    throw CodexAppServerError.invalidMessage("UTF-8")
                }
                try await AppServerAuthorizationFailure.check(authorize)
                try Task.checkCancellation()
                try boundary.beginWrite()
                defer { boundary.finishWrite() }
                try await task.send(.string(message))
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    // URLSession's send ignores task cancellation; a cancelled caller must not wait
                    // for its own timeout, e.g. while a stalled upgrade holds the first write.
                    if boundary.expire() {
                        task.cancel(with: .goingAway, reason: nil)
                    }
                    throw error
                }
                let failure = CodexAppServerError.webSocketSendTimedOut
                if boundary.expire() {
                    task.cancel(with: .goingAway, reason: nil)
                    throw failure
                }
                throw AppServerAuthorizationFailure(underlying: failure)
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }
}

final class AppServerNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        completionHandler(nil)
    }
}
