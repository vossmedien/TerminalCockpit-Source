import Darwin
import Foundation
import TerminalHostProtocol

/// One bounded subscription on the existing host socket; close to cancel only observation.
/// The original request remains recoverable by its token; explicit cancel releases its lease.
public final class HostStartObservation: @unchecked Sendable {
    private let lock = NSLock()
    private let readLock = NSLock()
    private var socket: Int32
    private var decoder = HostFrameDecoder()
    private let original: HostStartReservation

    fileprivate init(socket: Int32, original: HostStartReservation) {
        self.socket = socket
        self.original = original
    }

    deinit { close() }

    /// Blocking read for a utility task. Host changes wake this connection without polling or spawning.
    /// At most one reader; close() may interrupt it from a cancellation handler.
    public func next() throws -> HostStartReservation {
        readLock.lock()
        defer { readLock.unlock() }
        let descriptor = lock.withLock { socket >= 0 ? fcntl(socket, F_DUPFD_CLOEXEC, 0) : -1 }
        guard descriptor >= 0 else { throw HostAdmissionClientError.unavailable }
        defer { Darwin.close(descriptor) }
        let response = try HostStartAdmissionClient.read(descriptor, decoder: &decoder, peer: original.peerIdentity)
        return try HostStartAdmissionClient.validatedReservation(
            response,
            peer: original.peerIdentity,
            original: original,
        )
    }

    public func close() {
        lock.withLock {
            guard socket >= 0 else { return }
            shutdown(socket, SHUT_RDWR)
            Darwin.close(socket)
            socket = -1
        }
    }
}

public extension HostStartAdmissionClient {
    func watch(_ reservation: HostStartReservation) throws -> HostStartObservation {
        let (socket, _) = try connect(expected: reservation.peerIdentity)
        do {
            // Idle subscriptions wait for an event; close() supplies their cancellation boundary.
            var unlimited = timeval()
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &unlimited, socklen_t(MemoryLayout<timeval>.size))
            var request = HostRequest(operation: .watchStart)
            request.startTicket = reservation.ticket
            try HostSocket.writeAll(socket, HostFrame.control(request).encoded)
            return HostStartObservation(socket: socket, original: reservation)
        } catch { Darwin.close(socket); throw error }
    }
}
