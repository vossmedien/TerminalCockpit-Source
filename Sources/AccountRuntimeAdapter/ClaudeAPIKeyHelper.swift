import CryptoKit
import Darwin
import Foundation

/// A private Unix socket supplies the native CLI's apiKeyHelper. No credential enters the launch
/// configuration, shell environment, terminal host, filesystem or terminal output.
public final class ClaudeAPIKeyHelper: @unchecked Sendable {
    public let command: String
    private let source: DispatchSourceRead
    private let root: @Sendable () throws -> Int32?
    private let key: @Sendable () async -> String?
    private let nativeExecutable: String
    private let sessionID: String

    public init(
        identity: UUID, sessionID: UUID, accountID: UUID, nativeExecutable: URL,
        usesExecutableRevision: Bool = false, sessionScoped: Bool = false,
        root: @escaping @Sendable () throws -> Int32?,
        key: @escaping @Sendable () async -> String?,
    ) throws {
        self.root = root
        self.key = key
        self.nativeExecutable = nativeExecutable.resolvingSymlinksInPath().path
        self.sessionID = sessionID.uuidString.lowercased()
        // Stable across app restart, distinct across native CLI updates; old listeners cannot unlink the new socket.
        let revision = SHA256.hash(data: Data(self.nativeExecutable.utf8)).prefix(6)
            .map { String(format: "%02x", $0) }.joined()
        // A session-scoped socket lets a tile's new conversation on the same account listen beside the old one.
        let suffix = (usesExecutableRevision ? "-" + revision : "")
            + (sessionScoped ? "-" + sessionID.uuidString.prefix(8) : "")
        let path = "/private/tmp/tc-api-\(getuid())-\(identity.uuidString)-"
            + "\(accountID.uuidString.prefix(8))\(suffix).sock"
        let descriptor = try Self.listener(path)
        command = "/usr/bin/curl --fail --silent --show-error --max-time 5 --noproxy '*' "
            + "--unix-socket '\(path)' http://localhost/key"
        source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor,
            queue: .init(label: "cockpit.claude-api-key"),
        )
        source.setCancelHandler { close(descriptor); unlink(path) }
        source.setEventHandler { [weak self] in self?.acceptClient(descriptor) }
        source.resume()
    }

    deinit { source.cancel() }

    private func acceptClient(_ listener: Int32) {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        guard Self.prepareClient(client) else { close(client); return }
        Task.detached { [self] in
            defer { close(client) }
            var bytes = [UInt8](repeating: 0, count: 1024)
            let count = recv(client, &bytes, bytes.count, 0)
            guard count > 0 else { return }
            guard String(bytes: bytes.prefix(count), encoding: .utf8)?.hasPrefix("GET /key HTTP/") == true,
                  let owner = try? root(), let ownerInfo = Self.processInfo(owner), permits(client, root: owner)
            else { Self.reply(client, status: "403 Forbidden", body: ""); return }
            guard let credential = await key(), !credential.isEmpty else {
                Self.reply(client, status: "503 Service Unavailable", body: ""); return
            }
            // Check the selected root again after the keychain read; a stopped/replaced tile loses access.
            guard (try? root()) == owner,
                  Self.processInfo(owner)?.pbi_start_tvsec == ownerInfo.pbi_start_tvsec,
                  Self.processInfo(owner)?.pbi_start_tvusec == ownerInfo.pbi_start_tvusec,
                  permits(client, root: owner)
            else { Self.reply(client, status: "403 Forbidden", body: ""); return }
            Self.reply(client, status: "200 OK", body: credential)
        }
    }

    /// Detached Bash can exec Curl with the native parent; keep peers in the selected root's SID.
    /// This narrows helper access; it is not a sandbox against all code running as the same user.
    private func permits(_ client: Int32, root: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0, peer: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid(),
              getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0,
              Self.processPath(peer) == "/usr/bin/curl", let peerInfo = Self.processInfo(peer),
              getsid(peer) > 0, getsid(peer) == getsid(root),
              Self.processPath(Int32(peerInfo.pbi_ppid)) == nativeExecutable else { return false }
        var current = peer, sawNative = false, seen = Set<Int32>()
        while current > 1, seen.count < 32, seen.insert(current).inserted {
            guard let info = Self.processInfo(current) else { return false }
            if Self.processPath(current) == nativeExecutable {
                let arguments = Self.processArguments(current)
                guard Self.accepts(arguments, session: sessionID, helper: command) else { return false }
                sawNative = true
            }
            if current == root {
                return sawNative
            }
            current = Int32(info.pbi_ppid)
        }
        return false
    }

    /// Read argv only; the trailing environment in KERN_PROCARGS2 is never retained or exposed.
    private static func processArguments(_ pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return [] }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &bytes, &size, nil, 0) == 0 else { return [] }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, count <= 4096 else { return [] }
        var offset = MemoryLayout<Int32>.size
        while offset < size, bytes[offset] != 0 {
            offset += 1
        }
        while offset < size, bytes[offset] == 0 {
            offset += 1
        }
        var arguments: [String] = []
        while offset < size, arguments.count < count {
            let start = offset
            while offset < size, bytes[offset] != 0 {
                offset += 1
            }
            guard let argument = String(bytes: bytes[start ..< offset], encoding: .utf8) else { return [] }
            arguments.append(argument)
            offset += 1
        }
        return arguments
    }

    private static func processInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid()
        else { return nil }
        return info
    }

    private static func processPath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    private static func reply(_ client: Int32, status: String, body: String) {
        let response = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n" + body
        Array(response.utf8).withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = send(client, base.advanced(by: offset), buffer.count - offset, 0)
                if written < 0, errno == EINTR {
                    continue
                }
                guard written > 0 else { break }
                offset += written
            }
        }
    }

    private static func listener(_ path: String) throws -> Int32 {
        // A previous app may have exited abruptly. Remove only this owned, dead socket inode.
        try removeStaleSocket(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw helperError() }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            target.copyBytes(from: Array(path.utf8) + [0])
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { close(descriptor); throw helperError() }
        guard chmod(path, 0o600) == 0, listen(descriptor, 4) == 0 else {
            close(descriptor); unlink(path); throw helperError()
        }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        return descriptor
    }

    private static func removeStaleSocket(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT {
                return
            }
            throw helperError()
        }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK,
              info.st_mode & 0o777 == 0o600 else { throw helperError(EACCES) }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw helperError() }
        defer { close(probe) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result != 0, errno == ECONNREFUSED else { throw helperError(EADDRINUSE) }
        guard unlink(path) == 0 else { throw helperError() }
    }

    private static func helperError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}

extension ClaudeAPIKeyHelper {
    static func prepareClient(_ client: Int32) -> Bool {
        let flags = fcntl(client, F_GETFL)
        // Darwin inherits the listener's nonblocking mode; wait for the client's GET within the timeout.
        guard flags >= 0, preventClientSIGPIPE(client),
              fcntl(client, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return false }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        return setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
    }

    static func preventClientSIGPIPE(_ client: Int32) -> Bool {
        // Darwin rejects this option once the peer has closed; never reply without socket-local protection.
        var noSignal: Int32 = 1
        return setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0
    }
}

extension ClaudeAPIKeyHelper {
    static func accepts(_ arguments: [String], session: String, helper: String) -> Bool {
        guard value(after: "--session-id", in: arguments) == session || value(after: "--resume", in: arguments) ==
            session,
            arguments.contains("-p"),
            let settings = value(after: "--settings", in: arguments)?.data(using: .utf8),
            let decoded = try? JSONSerialization.jsonObject(with: settings) as? [String: Any]
        else { return false }
        // Legacy Bare remains valid. Full print mode must retain this isolated SDK contract;
        // duplicated/compact source flags cannot override the checked values later in argv.
        let full = value(after: "--setting-sources", in: arguments) == ""
            && arguments.contains("--strict-mcp-config") && arguments.contains("--verbose")
            && value(after: "--input-format", in: arguments) == "stream-json"
            && value(after: "--output-format", in: arguments) == "stream-json"
            && value(after: "--permission-prompt-tool", in: arguments) == "stdio"
            && value(after: "--permission-prompts", in: arguments) == "host"
            && decoded["autoMemoryEnabled"] as? Bool == false
            && arguments.filter { $0 == "--session-id" || $0 == "--resume" }.count == 1
            && [
                "--settings", "--setting-sources", "--session-id", "--resume", "--input-format", "--output-format",
                "--permission-prompt-tool", "--permission-prompts", "--strict-mcp-config",
            ].allSatisfy { flag in
                arguments.filter { $0 == flag }.count <= 1
                    && !arguments.contains { $0.hasPrefix(flag + "=") }
            }
        guard arguments.contains("--bare") || full else { return false }
        return decoded["apiKeyHelper"] as? String == helper
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}
