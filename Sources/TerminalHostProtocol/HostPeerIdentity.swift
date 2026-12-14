import Darwin
import Foundation

/// Numeric socket peer identity; independent of proc_pidpath availability for an existing host.
public struct HostPeerIdentity: Codable, Equatable, Sendable {
    public let processIdentifier: Int32
    public let seconds: UInt64
    public let microseconds: UInt64

    public init(processIdentifier: Int32, seconds: UInt64, microseconds: UInt64) {
        self.processIdentifier = processIdentifier
        self.seconds = seconds
        self.microseconds = microseconds
    }

    public var isCurrent: Bool {
        Self.capture(processIdentifier) == self
    }

    fileprivate static func capture(_ pid: Int32) -> Self? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize) == expectedSize,
              info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(), info.pbi_start_tvusec < 1_000_000
        else { return nil }
        return Self(processIdentifier: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

public extension HostSocket {
    static func peerIdentity(_ descriptor: Int32) throws -> HostPeerIdentity {
        guard peerIsCurrentUser(descriptor) else { throw HostSocketError.system("peer", EACCES) }
        var pid: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0,
              size == socklen_t(MemoryLayout<Int32>.size), pid > 0
        else { throw HostSocketError.system("peer identity", ESTALE) }
        guard let identity = HostPeerIdentity.capture(pid)
        else { throw HostSocketError.system("peer identity", ESTALE) }
        return identity
    }
}
