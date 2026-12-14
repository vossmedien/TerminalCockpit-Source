import Darwin
import Foundation
import TerminalHostProtocol

public struct HostResourceInventory: Sendable {
    public let capturedAt: Date
    public let peerIdentity: HostPeerIdentity
    public let sessions: [HostSessionInfo]

    public init(capturedAt: Date, peerIdentity: HostPeerIdentity, sessions: [HostSessionInfo]) {
        self.capturedAt = capturedAt
        self.peerIdentity = peerIdentity
        self.sessions = sessions
    }
}

public extension HostSessionLookup {
    /// One read-only list for all existing frontends/backends, without starting or attaching.
    /// Nil is definite absence under HostDiscovery's existing retained-host contract.
    static func resourceInventory(
        paths: HostPaths = .standard, timeout: TimeInterval = 2,
    ) throws -> HostResourceInventory? {
        guard let socket = try HostDiscovery.connectIfPresent(paths: paths, timeout: timeout) else { return nil }
        defer { close(socket) }
        let identity = try HostSocket.peerIdentity(socket)
        try HostSocket.writeAll(socket, HostFrame.control(HostRequest(operation: .list)).encoded)
        var decoder = HostFrameDecoder()
        let response = try HostSocket.readFrame(socket, decoder: &decoder).decode(HostResponse.self)
        guard response.version == HostResponse.protocolVersion, response.error == nil,
              let sessions = response.sessions,
              Set(sessions.map(\.key)).count == sessions.count,
              sessions.allSatisfy({ $0.processIdentifier > 0 }),
              identity.isCurrent
        else { throw HostSocketError.system("resource inventory", ESTALE) }
        return HostResourceInventory(capturedAt: Date(), peerIdentity: identity, sessions: sessions)
    }
}
