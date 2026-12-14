import CodexAppServerProtocol
import Foundation

/// A caller rejection or prewrite expiry is not a broken transport and must not fail unrelated requests.
struct AppServerAuthorizationFailure: Error {
    let underlying: any Error

    static func check(_ authorize: (@Sendable () async throws -> Void)?) async throws {
        do { try await authorize?() }
        catch { throw Self(underlying: error) }
    }
}

/// A queued deadline cannot close another request's shared socket or permit a late write.
final class AppServerWebSocketSendBoundary: @unchecked Sendable {
    private enum Phase: Equatable { case waiting, writing, completed, expired }
    private let lock = NSLock()
    private var phase = Phase.waiting

    func beginWrite() throws {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .waiting else {
            throw AppServerAuthorizationFailure(underlying: CodexAppServerError.webSocketSendTimedOut)
        }
        phase = .writing
    }

    func finishWrite() {
        lock.lock()
        defer { lock.unlock() }
        phase = .completed
    }

    /// Only an in-flight write can have an uncertain wire outcome requiring transport closure.
    func expire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if phase == .writing {
            return true
        }
        if phase == .waiting {
            phase = .expired
        }
        return false
    }
}

extension CodexAppServerClient {
    func sendRequest(
        method: String, params: JSONValue?, timeout: Duration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> JSONValue {
        if let terminalFailure {
            throw terminalFailure
        }
        let writeDeadline = ContinuousClock.now.advanced(by: timeout)
        let id = nextID
        nextID += 1
        let request = JSONRPCRequest(method: method, id: id, params: params)
        let response = PendingAppServerResponse()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.timeoutRequest(id: id)
        }
        pending[id] = PendingAppServerRequest(method: method, response: response, timeout: timeoutTask)

        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await send(
                    request, timeout: timeout, requestID: id, requestMethod: method, writeDeadline: writeDeadline,
                ) {
                    try await authorize?()
                    try await self.requirePendingAuthorization(id: id)
                }
            } catch let failure as AppServerAuthorizationFailure {
                pending.removeValue(forKey: id)?.timeout.cancel()
                response.resolve(.failure(failure.underlying))
            } catch is CancellationError {
                cancelRequest(id: id, method: method)
            } catch {
                pending.removeValue(forKey: id)?.timeout.cancel()
                let failure = CodexAppServerError.transportClosed(knownTerminationStatus)
                response.resolve(.failure(failure))
                await invalidateTransport(with: failure)
            }
            return try await response.value()
        } onCancel: {
            Task { await self.cancelRequest(id: id, method: method) }
        }
    }

    private func requirePendingAuthorization(id: Int) throws {
        try Task.checkCancellation()
        guard pending[id] != nil else { throw CancellationError() }
        if let terminalFailure {
            throw terminalFailure
        }
    }

    func send(
        _ message: some Encodable,
        timeout: Duration = .seconds(10),
        requestID: Int? = nil, requestMethod: String = "stdio/write",
        writeDeadline: ContinuousClock.Instant? = nil,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        var data = try JSONEncoder().encode(message)
        if let webSocketWriter {
            guard data.count <= maximumFrameBytes else {
                throw CodexAppServerError.frameTooLarge(
                    maximumBytes: maximumFrameBytes,
                    observedBytes: data.count,
                )
            }
            try await webSocketWriter.send(data, timeout: timeout, authorize: authorize)
            return
        }
        try await AppServerAuthorizationFailure.check(authorize)
        try Task.checkCancellation()
        if let terminalFailure {
            throw terminalFailure
        }
        data.append(0x0A)
        guard let inputWriter else { throw CodexAppServerError.transportClosed(knownTerminationStatus) }
        do {
            try await inputWriter.send(
                data, requestID: requestID, method: requestMethod, timeout: timeout, deadline: writeDeadline,
            ) {
                try await authorize?()
                try await self.requireStdioWriteAuthorization()
            }
        } catch let failure as AppServerAuthorizationFailure {
            throw failure
        } catch {
            let failure = CodexAppServerError.transportClosed(knownTerminationStatus)
            await invalidateTransport(with: failure)
            throw failure
        }
    }

    private func requireStdioWriteAuthorization() throws {
        try Task.checkCancellation()
        if let terminalFailure {
            throw terminalFailure
        }
        guard !stopping else { throw CodexAppServerError.transportClosed(knownTerminationStatus) }
    }
}
