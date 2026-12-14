import Darwin
import Foundation

/// Optional observation of the process identity retained when a terminal starts or reattaches.
/// Reading must validate that binding without starting, attaching or signalling a process.
@MainActor
public protocol TerminalProcessIdentityReading: AnyObject {
    var existingProcessIdentity: TerminalProcessIdentity? { get }
}

public struct TerminalProcessIdentity: Equatable, Sendable {
    public let processIdentifier: Int32
    public let seconds: UInt64
    public let microseconds: UInt64

    public init(processIdentifier: Int32, seconds: UInt64, microseconds: UInt64) {
        self.processIdentifier = processIdentifier
        self.seconds = seconds
        self.microseconds = microseconds
    }

    /// Reads the OS process birth tuple. PID reuse never validates as the same process.
    public static func capture(_ pid: Int32) -> Self? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(),
              info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000,
              info.pbi_status != UInt32(SZOMB) else { return nil }
        return .init(processIdentifier: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}
