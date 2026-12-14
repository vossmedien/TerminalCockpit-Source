import Foundation

/// One received WebSocket frame; only text frames are delivered to the session.
enum RelayFrame: Sendable, Equatable {
    case text(String)
    case binary
}

enum RelayError: Error, Equatable {
    /// The server answered the upgrade with HTTP 401 or 403.
    case rejected
    case notOpen
    case closed
    case pingTimeout
}

/// Internal seam so the connection logic runs against a scripted socket in tests.
protocol RelaySocket: Sendable {
    /// Returns once the handshake completed; throws `RelayError.rejected` or the transport error otherwise.
    func awaitOpen() async throws
    func receive() async throws -> RelayFrame
    func ping() async throws
    func send(_ text: String) async throws
    /// Idempotent; unblocks a pending `receive()`.
    func cancel()
}

typealias RelaySocketFactory = @Sendable (URLRequest) -> any RelaySocket
typealias RelaySleep = @Sendable (TimeInterval) async throws -> Void
