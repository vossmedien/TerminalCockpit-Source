import Darwin
import Foundation

public enum HostSocketError: Error, Equatable, LocalizedError {
    case pathTooLong
    case system(String, Int32)
    case closed
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .pathTooLong:
            String(localized: "Der Pfad zum Terminal-Host ist zu lang.", bundle: .main)
        case .system:
            String(localized: "Der Terminal-Host ist nicht sicher erreichbar.", bundle: .main)
        case .closed:
            String(localized: "Die Verbindung zum Terminal-Host wurde unterbrochen.", bundle: .main)
        case .timedOut:
            String(localized: "Der Terminal-Host hat nicht rechtzeitig geantwortet.", bundle: .main)
        }
    }
}

/// Thin wrappers around Unix domain sockets shared by the host, the attach client and the app.
public enum HostSocket {
    public static func connect(path: String, timeout: TimeInterval? = nil) throws -> Int32 {
        let descriptor = try makeSocket()
        do {
            var address = try address(for: path)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw HostSocketError.system("connect", errno) }
            if let timeout {
                setTimeout(descriptor, timeout)
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    /// Binds a listening socket readable and writable only by the owner.
    public static func listen(path: String) throws -> Int32 {
        let descriptor = try makeSocket()
        unlink(path)
        var address = try address(for: path)
        let previousMask = umask(0o077)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previousMask)
        guard bound == 0, Darwin.listen(descriptor, 16) == 0 else {
            let code = errno
            close(descriptor)
            throw HostSocketError.system("bind", code)
        }
        chmod(path, 0o600)
        return descriptor
    }

    /// True when the connected peer runs as the same user.
    public static func peerIsCurrentUser(_ descriptor: Int32) -> Bool {
        var uid = uid_t()
        var gid = gid_t()
        return getpeereid(descriptor, &uid, &gid) == 0 && uid == getuid()
    }

    public static func setNonBlocking(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    }

    public static func setTimeout(_ descriptor: Int32, _ seconds: TimeInterval) {
        var value = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &value, size)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &value, size)
    }

    /// Writes every byte on a blocking descriptor.
    public static func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) throws {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return write(descriptor, base + offset, bytes.count - offset)
            }
            if written < 0 {
                if errno == EINTR {
                    continue
                }
                throw errno == EAGAIN ? HostSocketError.timedOut : HostSocketError.system("write", errno)
            }
            offset += written
        }
    }

    package static let readChunkCapacity = 4096

    /// Reads frames until one is complete; blocking, bounded by the socket timeout.
    public static func readFrame(_ descriptor: Int32, decoder: inout HostFrameDecoder) throws -> HostFrame {
        try readFrame(descriptor, decoder: &decoder, chunkCapacity: readChunkCapacity)
    }

    package static func readFrame(
        _ descriptor: Int32,
        decoder: inout HostFrameDecoder,
        chunkCapacity: Int,
    ) throws -> HostFrame {
        if let frame = try decoder.next() {
            return frame
        }
        let capacity = max(1, chunkCapacity)
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { buffer in
            guard let baseAddress = buffer.baseAddress else {
                throw HostSocketError.system("read", ENOMEM)
            }
            while true {
                let count = read(descriptor, baseAddress, capacity)
                if count == 0 {
                    throw HostSocketError.closed
                }
                if count < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw errno == EAGAIN ? HostSocketError.timedOut : HostSocketError.system("read", errno)
                }
                decoder.append(UnsafeBufferPointer(start: baseAddress, count: count))
                if let frame = try decoder.next() {
                    return frame
                }
            }
        }
    }

    private static func makeSocket() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw HostSocketError.system("socket", errno) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        return descriptor
    }

    private static func address(for path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw HostSocketError.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }
}
