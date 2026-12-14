import Foundation
import Synchronization

/// `URLSessionWebSocketTask` behind `RelaySocket`. Handshake completion comes from the session delegate.
final class URLSessionRelaySocket: NSObject, RelaySocket, URLSessionWebSocketDelegate, @unchecked Sendable {
    private enum Handshake {
        case pending([CheckedContinuation<Void, any Error>])
        case done(Result<Void, any Error>)
    }

    private struct Core {
        var handshake = Handshake.pending([])
        var session: URLSession?
        var task: URLSessionWebSocketTask?
    }

    private static let maximumMessageSize = 16 * 1024 * 1024
    private static let pongDeadline: TimeInterval = 10

    private let core = Mutex(Core())

    static func make(_ request: URLRequest) -> URLSessionRelaySocket {
        let socket = URLSessionRelaySocket()
        let session = URLSession(configuration: .ephemeral, delegate: socket, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = maximumMessageSize
        socket.core.withLock {
            $0.session = session
            $0.task = task
        }
        task.resume()
        return socket
    }

    func awaitOpen() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let settled: Result<Void, any Error>? = core.withLock { core in
                switch core.handshake {
                case let .pending(waiting):
                    core.handshake = .pending(waiting + [continuation])
                    return nil
                case let .done(result):
                    return result
                }
            }
            if let settled {
                continuation.resume(with: settled)
            }
        }
    }

    func receive() async throws -> RelayFrame {
        guard let task = core.withLock({ $0.task }) else { throw RelayError.closed }
        switch try await task.receive() {
        case let .string(text): return .text(text)
        default: return .binary
        }
    }

    func send(_ text: String) async throws {
        guard let task = core.withLock({ $0.task }) else { throw RelayError.closed }
        try await task.send(.string(text))
    }

    func ping() async throws {
        guard let task = core.withLock({ $0.task }) else { throw RelayError.closed }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    task.sendPing(pongReceiveHandler: Self.pongHandler(continuation))
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(Self.pongDeadline))
                // The pong handler ignores cancellation; closing the task makes it and `receive()` fail.
                task.cancel(with: .goingAway, reason: nil)
                throw RelayError.pingTimeout
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    /// Resumes the ping's continuation once. The pong handler can run twice: for the pong, and again
    /// with an error when the deadline cancels the task; a second resume trapped the app (build 1984,
    /// 20.11.2026, `CheckedContinuation.resume(throwing:)`).
    static func pongHandler(
        _ continuation: CheckedContinuation<Void, any Error>,
    ) -> @Sendable ((any Error)?) -> Void {
        let once = ResumeOnce()
        return { error in
            guard once.claim() else { return }
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    func cancel() {
        let (session, task) = core.withLock { ($0.session, $0.task) }
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        settle(.failure(RelayError.closed))
    }

    private func settle(_ result: Result<Void, any Error>) {
        let waiting: [CheckedContinuation<Void, any Error>] = core.withLock { core in
            guard case let .pending(waiting) = core.handshake else { return [] }
            core.handshake = .done(result)
            return waiting
        }
        for continuation in waiting {
            continuation.resume(with: result)
        }
    }

    func urlSession(
        _: URLSession, webSocketTask _: URLSessionWebSocketTask, didOpenWithProtocol _: String?,
    ) {
        settle(.success(()))
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        if status == 401 || status == 403 {
            settle(.failure(RelayError.rejected))
        } else {
            settle(.failure(error ?? RelayError.closed))
        }
    }
}

/// The first `claim()` wins; every later one returns false.
private final class ResumeOnce: Sendable {
    private let claimed = Mutex(false)

    func claim() -> Bool {
        claimed.withLock { done in
            defer { done = true }
            return !done
        }
    }
}
