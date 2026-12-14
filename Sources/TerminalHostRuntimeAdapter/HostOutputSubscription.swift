import Darwin
import Foundation
import TerminalHostProtocol

/// A read-only attachment retains the existing host lease without a rendered terminal.
/// Closing it detaches; stopping a process remains an explicit host signal operation.
public final class HostOutputSubscription: Sendable {
    public let processIdentifier: Int32
    public let output: AsyncStream<Data>
    private let reader: HostOutputReader

    fileprivate init(processIdentifier: Int32, reader: HostOutputReader) {
        self.processIdentifier = processIdentifier
        self.reader = reader
        output = reader.output
    }

    public func detach() {
        reader.detach()
    }

    deinit {
        reader.detach()
    }
}

public extension HostOutputSubscription {
    /// Caller first opens the key through the existing host control path. The process identity
    /// returned by open must still match before accepting this attachment or its replay.
    static func connect(
        paths: HostPaths, key: String, processIdentifier: Int32, offset: UInt64 = 0,
        timeout: TimeInterval = 2,
    ) throws
        -> HostOutputSubscription {
        let socket = try HostSocket.connect(path: paths.socket, timeout: timeout)
        do {
            guard HostSocket.peerIsCurrentUser(socket) else { throw HostSocketError.system("peer", EACCES) }
            var request = HostRequest(operation: .attach, key: key)
            request.offset = offset
            // The host refuses before handing the session over, so a stale PID never detaches its subscriber.
            request.expectedProcessIdentifier = processIdentifier
            try HostSocket.writeAll(socket, HostFrame.control(request).encoded)
            var decoder = HostFrameDecoder()
            let response = try HostSocket.readFrame(socket, decoder: &decoder).decode(HostResponse.self)
            guard response.version == HostResponse.protocolVersion else {
                throw HostSocketError.system("version", EPROTONOSUPPORT)
            }
            guard response.error == nil, response.processIdentifier == processIdentifier else {
                throw HostSocketError.system("process identity", ESTALE)
            }
            HostSocket.setTimeout(socket, 0)
            let reader = HostOutputReader(socket: socket, decoder: decoder)
            reader.start()
            return HostOutputSubscription(processIdentifier: processIdentifier, reader: reader)
        } catch {
            close(socket)
            throw error
        }
    }
}

/// The blocking read runs off the main actor. Only the reader closes its descriptor: detach
/// uses shutdown to wake it, avoiding a close/reused-FD race with an in-flight read.
private final class HostOutputReader: @unchecked Sendable {
    let output: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var socket: Int32?
    private var decoder: HostFrameDecoder

    init(socket: Int32, decoder: HostFrameDecoder) {
        let pair = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(16))
        output = pair.stream
        continuation = pair.continuation
        self.socket = socket
        self.decoder = decoder
        continuation.onTermination = { [weak self] _ in self?.detach() }
    }

    func start() {
        DispatchQueue(label: "de.exampleorg.TerminalCockpit.host-output", qos: .utility).async {
            self.read()
        }
    }

    func detach() {
        lock.withLock {
            if let socket {
                _ = shutdown(socket, SHUT_RDWR)
            }
        }
    }

    private func read() {
        guard let descriptor = lock.withLock({ socket }) else { return }
        defer {
            lock.withLock {
                socket = nil
                close(descriptor)
            }
            continuation.finish()
        }
        while true {
            do {
                let frame = try HostSocket.readFrame(descriptor, decoder: &decoder)
                switch frame.kind {
                case .output:
                    continuation.yield(Data(frame.payload))
                case .exit:
                    return
                default:
                    return
                }
            } catch {
                return
            }
        }
    }
}
