import Darwin
import Foundation

/// PID alone is not an identity. Birth time is captured with native microsecond precision.
public struct ProcessStartIdentity: Codable, Equatable, Hashable, Sendable {
    public let seconds: UInt64
    public let microseconds: UInt64

    public init(seconds: UInt64, microseconds: UInt64) {
        self.seconds = seconds
        self.microseconds = microseconds
    }

    public static func capture(_ processIdentifier: Int32) -> Self? {
        guard processIdentifier > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(processIdentifier), info.pbi_start_tvusec < 1_000_000
        else { return nil }
        return Self(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

package enum ProcessIdentities {
    /// Read-only native enumeration before ps; no command lines, environments or process signals.
    static func captureAll() throws -> [Int32: ProcessStartIdentity] {
        let count = proc_listallpids(nil, 0)
        guard count > 0, count < 65472 else { throw ProcessSampleError.incompleteEvidence }
        var identifiers = [Int32](repeating: 0, count: Int(count) + 64)
        let captured = identifiers.withUnsafeMutableBytes {
            proc_listallpids($0.baseAddress, Int32($0.count))
        }
        guard captured > 0, captured < identifiers.count else {
            throw ProcessSampleError.incompleteEvidence
        }
        return capture(identifiers.prefix(Int(captured)))
    }

    static func capture(_ identifiers: some Sequence<Int32>) -> [Int32: ProcessStartIdentity] {
        var result: [Int32: ProcessStartIdentity] = [:]
        for identifier in identifiers {
            if let identity = ProcessStartIdentity.capture(identifier) {
                result[identifier] = identity
            }
        }
        return result
    }
}
