import Darwin
import Foundation
import os
import TerminalHostProtocol

/// This Mac's end of the relay (ADR 0063). A remote session's `relay <name>` reaches it through
/// the reverse tunnel; its token selects that session's registration, and only the commands
/// registered at its launch can run. An unknown token or name is refused without running anything.
public final class RemoteCallbackServer: @unchecked Sendable {
    public struct Registration: Sendable {
        public let commands: [String: RemoteRelayCommand]
        /// `cockpit-sync`: the session committed; bring its branch here.
        public let sync: @Sendable () -> Void
        /// After any relayed command, e.g. to refresh the transcript mirror.
        public let relayed: @Sendable () -> Void

        public init(
            commands: [RemoteRelayCommand], sync: @escaping @Sendable () -> Void,
            relayed: @escaping @Sendable () -> Void,
        ) {
            self.commands = Dictionary(commands.map { ($0.name, $0) }) { first, _ in first }
            self.sync = sync
            self.relayed = relayed
        }
    }

    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "RemoteRelay")
    private let lock = NSLock()
    private var registrations: [String: Registration] = [:]
    private var listening: Int32 = -1

    public init() {}

    public func register(token: String, _ registration: Registration) {
        lock.withLock { registrations[token] = registration }
    }

    public func unregister(token: String) {
        lock.withLock { registrations[token] = nil }
    }

    /// Listens on `path` once; later calls keep the running listener.
    public func start(path: String) throws {
        let descriptor = try lock.withLock { () -> Int32 in
            guard listening < 0 else { return -1 }
            listening = try HostSocket.listen(path: path)
            return listening
        }
        guard descriptor >= 0 else { return }
        Thread.detachNewThread { [weak self] in
            while let self {
                let connection = accept(descriptor, nil, nil)
                if connection < 0 {
                    if errno == EINTR || errno == ECONNABORTED {
                        continue
                    }
                    return
                }
                Thread.detachNewThread { self.serve(connection) }
            }
        }
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }
        guard HostSocket.peerIsCurrentUser(connection) else { return }
        var on: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        HostSocket.setTimeout(connection, 10)
        var decoder = HostFrameDecoder()
        guard let frame = try? HostSocket.readFrame(connection, decoder: &decoder),
              let request = try? frame.decode(HostRelayRequest.self) else { return }
        let registration = lock.withLock { registrations[request.token] }
        let command = registration?.commands[request.name]
        guard let registration, command != nil || request.name == HostRelay.syncName else {
            Self.logger.error("relay refused \(request.name, privacy: .public)")
            _ = try? HostSocket.writeAll(connection, HostFrame.control(HostRelayResponse(error: "refused")).encoded)
            return
        }
        guard (try? HostSocket.writeAll(connection, HostFrame.control(HostRelayResponse()).encoded)) != nil else {
            return
        }
        HostSocket.setTimeout(connection, 0)
        guard let command else {
            registration.sync()
            _ = try? HostSocket.writeAll(connection, HostFrame.exit(status: 0).encoded)
            return
        }
        RemoteRelayExecution(command: command, connection: connection, decoder: decoder).run()
        registration.relayed()
    }
}
