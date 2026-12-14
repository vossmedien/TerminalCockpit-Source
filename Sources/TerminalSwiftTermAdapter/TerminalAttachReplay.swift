import Darwin
import Foundation
import TerminalHostProtocol

/// The replay of a reattached session, still on the connection that answered `open`/`reopen`
/// (TC#84). The control reply proves the process; its up to 2 MiB of recorded output is read
/// later by the background attach, so the main actor never waits for the host to send it.
final class HostPendingReplay: @unchecked Sendable {
    let length: Int
    private let lock = NSLock()
    private var socket: Int32
    private var isReading = false
    private var decoder: HostFrameDecoder

    init(socket: Int32, decoder: HostFrameDecoder, length: Int) {
        self.socket = socket
        self.decoder = decoder
        self.length = length
    }

    deinit {
        if socket >= 0 {
            close(socket)
        }
    }

    /// Reads the replay frame once and closes the connection; bounded by the socket's timeout.
    func read() throws -> [UInt8] {
        let descriptor = try lock.withLock {
            guard socket >= 0, !isReading else { throw HostClientError.rejected("replay already read") }
            isReading = true
            return socket
        }
        defer {
            lock.withLock {
                close(socket)
                socket = -1
            }
        }
        return try Self.read(descriptor, decoder: &decoder, length: length)
    }

    /// Ends a read under way, or fails a later one.
    func cancel() {
        lock.withLock {
            guard socket >= 0 else { return }
            shutdown(socket, SHUT_RDWR)
        }
    }

    static func read(_ socket: Int32, decoder: inout HostFrameDecoder, length: Int) throws -> [UInt8] {
        let replay = try HostSocket.readFrame(socket, decoder: &decoder)
        guard replay.kind == .output, replay.payload.count == length else {
            throw HostClientError.rejected("invalid replay frame")
        }
        return replay.payload
    }
}

extension TerminalHostClient {
    /// A replay read here, handed on unread, or absent.
    struct ReplayBody {
        var bytes: [UInt8] = []
        var pending: HostPendingReplay?
    }

    /// Exchanges `request` on `socket` and closes it, unless a deferred replay keeps it open.
    func exchange(
        _ request: HostRequest, owning socket: Int32, deferringReplay: Bool,
    ) throws -> (HostResponse, ReplayBody) {
        var decoder = HostFrameDecoder()
        let response: HostResponse
        do {
            response = try exchangeControl(request, on: socket, decoder: &decoder)
        } catch {
            close(socket)
            throw error
        }
        guard let length = response.replayLength else {
            close(socket)
            return (response, ReplayBody())
        }
        guard !deferringReplay else {
            return (response, ReplayBody(pending: HostPendingReplay(socket: socket, decoder: decoder, length: length)))
        }
        defer { close(socket) }
        return try (response, ReplayBody(bytes: HostPendingReplay.read(socket, decoder: &decoder, length: length)))
    }
}
