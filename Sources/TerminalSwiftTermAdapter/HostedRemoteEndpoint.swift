import Darwin
import Foundation

/// Where a hosted Codex CLI's `--remote` backend lives and whether anything still serves it.
///
/// A Codex CLI started with `--remote ws://127.0.0.1:<port> resume <thread>` talks to a session
/// app server the Cockpit owns. When that server is gone the CLI can neither work nor be reattached
/// to a tile; it only burns CPU. Only a refused connection proves the server is gone: a timeout, an
/// unreachable host or an unreadable argv proves nothing and never authorizes ending a process.
public enum HostedRemoteEndpoint {
    public enum Reachability: Equatable, Sendable {
        /// Something listens on the endpoint.
        case served
        /// Nothing listens: the app server this CLI names is gone.
        case refused
        /// Not provable right now (timeout, DNS, non-loopback host).
        case unknown
    }

    public struct Target: Equatable, Sendable {
        public let host: String
        public let port: UInt16
    }

    /// The single `--remote` target of a Codex CLI invocation.
    public static func target(_ arguments: [String]) -> Target? {
        guard arguments.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) == "codex" else { return nil }
        let flags = arguments.indices.filter { arguments[$0] == "--remote" || arguments[$0].hasPrefix("--remote=") }
        guard flags.count == 1, let index = flags.first else { return nil }
        let value = arguments[index] == "--remote"
            ? (index + 1 < arguments.count ? arguments[index + 1] : "")
            : String(arguments[index].dropFirst("--remote=".count))
        guard let url = URL(string: value), let scheme = url.scheme, scheme == "ws" || scheme == "wss",
              let host = url.host, let port = url.port, (1 ... 65535).contains(port) else { return nil }
        return Target(host: host, port: UInt16(port))
    }

    /// True for a hosted CLI that resumes a conversation through a local app server.
    public static func isManagedRemoteCLI(_ arguments: [String]) -> Bool {
        target(arguments) != nil && arguments.contains("resume")
    }

    /// One bounded probe. Only loopback is probed: a hosted CLI's backend is a local app server, and
    /// a foreign host would turn this rule into a network action.
    public static func reachability(_ target: Target, timeout: TimeInterval = 0.3) -> Reachability {
        guard let address = loopbackAddress(target) else { return .unknown }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .unknown }
        defer { close(descriptor) }
        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else { return .unknown }
        let result = withUnsafePointer(to: address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 {
            return .served
        }
        guard errno == EINPROGRESS else { return errno == ECONNREFUSED ? .refused : .unknown }
        var event = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&event, 1, Int32((timeout * 1000).rounded()))
        guard ready > 0 else { return .unknown }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return .unknown }
        if error == 0 {
            return .served
        }
        return error == ECONNREFUSED ? .refused : .unknown
    }

    private static func loopbackAddress(_ target: Target) -> sockaddr_in? {
        guard ["127.0.0.1", "localhost", "::1"].contains(target.host) else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = target.port.bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else { return nil }
        return address
    }
}
