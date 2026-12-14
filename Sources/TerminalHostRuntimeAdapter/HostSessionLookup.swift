import Darwin
import Foundation
import TerminalHostProtocol

/// Read-only discovery. A missing host is distinct from a malformed or unreachable response;
/// CodexRuntime additionally checks its private native identity before launching anything.
public enum HostSessionLookup {
    public static func processIdentifier(
        for key: String, paths: HostPaths = .standard, timeout: TimeInterval = 2,
    ) throws -> Int32? {
        guard let socket = try HostDiscovery.connectIfPresent(paths: paths, timeout: timeout) else { return nil }
        defer { close(socket) }
        guard HostSocket.peerIsCurrentUser(socket) else { throw HostSocketError.system("peer", EACCES) }
        try HostSocket.writeAll(socket, HostFrame.control(HostRequest(operation: .list)).encoded)
        var decoder = HostFrameDecoder()
        let response = try HostSocket.readFrame(socket, decoder: &decoder).decode(HostResponse.self)
        guard response.version == HostResponse.protocolVersion,
              response.error == nil, let sessions = response.sessions else {
            throw HostSocketError.system("discovery", EPROTO)
        }
        let matching = sessions.filter { $0.key == key }
        guard matching.count <= 1 else { throw HostSocketError.system("process identity", ESTALE) }
        return matching.first?.processIdentifier
    }
}
