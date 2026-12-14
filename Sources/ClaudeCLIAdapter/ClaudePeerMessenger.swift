import Darwin
import Foundation

/// Why a message could not go over a session's own socket; the caller then types it instead.
public enum ClaudePeerUnavailable: String, Error, Sendable {
    /// No session record for the process yet (still starting) or none at all.
    case noRecord
    /// A record of another protocol, process or start time.
    case unsupportedRecord
    case pathTooLong
    /// Nothing listens there any more (a stale socket of an ended process).
    case refused
    /// Something else than the tile's process answers at the socket.
    case otherListener
    case writeFailed
    case tooLong
    /// The user's text to a tile in auto mode, whose classifier would not take it as theirs.
    case autoMode
}

/// Claude Code's local socket of one running session: where it listens and its conversation.
public struct ClaudePeerSocket: Equatable, Sendable {
    public let pid: Int32
    public let path: String
    /// The conversation the process records as its own; nil when the record names none.
    public let sessionID: UUID?

    public init(pid: Int32, path: String, sessionID: UUID? = nil) {
        self.pid = pid
        self.path = path
        self.sessionID = sessionID
    }
}

/// Finds a session's socket and writes a message to it (Claude Code 2.1.285, `peerProtocol` 1).
/// Every Claude process records itself in `<config>/sessions/<pid>.json` with its socket, start
/// time and conversation. Anything unknown ends in `ClaudePeerUnavailable`, never in a guess.
/// No auth line: Claude Code requires it only on Windows, and a connection without it is recorded
/// with the kernel-verified PID of the Cockpit, which a sender name alone never proves. The
/// session's key is therefore never read. Blocking I/O: call it off the main thread.
public enum ClaudePeerMessenger {
    public static let supportedProtocol = 1

    public static func socket(
        pid: Int32, configurationDirectory: URL?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
    ) throws -> ClaudePeerSocket {
        let sessions = (configurationDirectory ?? home.appendingPathComponent(".claude", isDirectory: true))
            .appendingPathComponent("sessions", isDirectory: true)
        guard let data = try? Data(contentsOf: sessions.appendingPathComponent("\(pid).json")),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw ClaudePeerUnavailable.noRecord }
        guard (record["pid"] as? NSNumber)?.int32Value == pid,
              (record["peerProtocol"] as? NSNumber)?.intValue == supportedProtocol,
              let path = record["messagingSocketPath"] as? String, !path.isEmpty,
              startMatches(record["procStart"] as? String, pid: pid)
        else { throw ClaudePeerUnavailable.unsupportedRecord }
        let sessionID = (record["sessionId"] as? String).flatMap(UUID.init(uuidString:))
        return ClaudePeerSocket(pid: pid, path: path, sessionID: sessionID)
    }

    /// Writes the message and closes the writing side; the receiver answers nothing.
    public static func send(_ envelope: ClaudePeerEnvelope, to socket: ClaudePeerSocket) throws {
        guard envelope.content.utf8.count <= ClaudePeerEnvelope.maximumBodyBytes + 512 else {
            throw ClaudePeerUnavailable.tooLong
        }
        let payload = try envelope.lines(token: nil)
        let descriptor = try connect(to: socket.path, expecting: socket.pid)
        defer { close(descriptor) }
        let written = payload.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let count = write(descriptor, base + offset, buffer.count - offset)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard written else { throw ClaudePeerUnavailable.writeFailed }
        // The receiver reads what is buffered up to the end of the stream.
        shutdown(descriptor, SHUT_WR)
    }

    static func connect(to path: String, expecting pid: Int32) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path)
        else { throw ClaudePeerUnavailable.pathTooLong }
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ClaudePeerUnavailable.refused }
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(descriptor)
            throw ClaudePeerUnavailable.refused
        }
        var peer: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0, peer == pid else {
            close(descriptor)
            throw ClaudePeerUnavailable.otherListener
        }
        return descriptor
    }

    /// The record's start time must be the process's own: a record left by an ended process whose
    /// PID came back names another session. 2.1.285 writes it in `ps` lstart format in UTC (the
    /// live probe of 29.09.2026); local time is accepted too. A format this version does not know
    /// leaves the check to the socket's peer PID.
    static func startMatches(_ text: String?, pid: Int32) -> Bool {
        guard let text else { return true }
        let compact = text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        let recorded = [TimeZone(identifier: "UTC"), TimeZone.current].compactMap { zone -> Date? in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
            return formatter.date(from: compact)
        }
        guard !recorded.isEmpty else { return true }
        guard let started = processStart(pid) else { return false }
        return recorded.contains { abs($0.timeIntervalSince(started)) < 2 }
    }

    static func processStart(_ pid: Int32) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
