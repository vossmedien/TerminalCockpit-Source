import Foundation
import LeitstandFeature

/// WebSocket client to the Leitstand relay (ADR 0064). Outbound text goes through `send`;
/// inbound text, open/close and state changes arrive on the main actor through the callbacks.
public final class LeitstandRelayConnection: LeitstandTransport {
    public enum State: Sendable, Equatable {
        case stopped
        case missingToken
        case connecting
        case open
        case waiting(retryIn: TimeInterval)
        /// The server answered the upgrade with HTTP 401 or 403.
        case rejected
    }

    private let engine: RelayEngine

    /// `token` is asked on every connect attempt; `nil` or empty parks the client in `.missingToken`.
    public convenience init(
        url: URL,
        token: @escaping @Sendable () async -> String?,
        onOpen: @escaping @MainActor @Sendable () -> Void,
        onClose: @escaping @MainActor @Sendable () -> Void,
        onText: @escaping @MainActor @Sendable (String) -> Void,
        onState: @escaping @MainActor @Sendable (State) -> Void,
    ) {
        self.init(
            url: url, token: token,
            callbacks: RelayCallbacks(onOpen: onOpen, onClose: onClose, onText: onText, onState: onState),
            environment: RelayEnvironment(
                makeSocket: { URLSessionRelaySocket.make($0) },
                sleep: { try await Task.sleep(for: .seconds($0)) },
                now: { ProcessInfo.processInfo.systemUptime },
                jitter: { Double.random(in: 0 ... 1) },
            ),
        )
    }

    init(
        url: URL, token: @escaping @Sendable () async -> String?,
        callbacks: RelayCallbacks, environment: RelayEnvironment,
    ) {
        engine = RelayEngine(url: url, token: token, callbacks: callbacks, environment: environment)
    }

    public var state: State {
        get async { await engine.currentState }
    }

    /// Starts connecting; no-op while already running.
    public func start() async {
        await engine.start()
    }

    /// Closes the connection and stops reconnecting.
    public func stop() async {
        await engine.stop()
    }

    /// Skips the backoff wait, or drops an open connection and reconnects (settings change, wake from sleep).
    public func reconnectNow() async {
        await engine.reconnectNow()
    }

    /// Throws while no connection is open.
    public func send(_ text: String) async throws {
        try await engine.send(text)
    }
}
