import Darwin

package enum ProcessFootprint {
    /// One inexpensive libproc read, bracketed by birth identity; no vmmap subprocess.
    package static func bytes(for pid: Int32, expected: ProcessStartIdentity?) -> UInt64? {
        guard let expected, ProcessStartIdentity.capture(pid) == expected else { return nil }
        var usage = rusage_info_v0()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        guard result == 0, ProcessStartIdentity.capture(pid) == expected else { return nil }
        return usage.ri_phys_footprint
    }
}
