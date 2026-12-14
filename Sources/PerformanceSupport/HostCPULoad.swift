import Darwin

/// The host's cumulative CPU ticks over all cores (`HOST_CPU_LOAD_INFO`). Two readings give the
/// aggregate CPU use between them, the measure of the shared host rule (`100 - idle %`); a single
/// process above 80 % and the load average are not that measure.
public struct HostCPUTicks: Equatable, Sendable {
    public var busy: UInt64
    public var total: UInt64

    public init(busy: UInt64, total: UInt64) {
        self.busy = busy
        self.total = total
    }

    /// One kernel read, no sampling delay; nil when the kernel refuses it.
    public static func current() -> HostCPUTicks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size,
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = info.cpu_ticks
        let user = UInt64(ticks.0), system = UInt64(ticks.1), idle = UInt64(ticks.2), nice = UInt64(ticks.3)
        return HostCPUTicks(busy: user + system + nice, total: user + system + idle + nice)
    }

    /// Aggregate CPU use in percent since `earlier`; nil without elapsed ticks or after a counter reset.
    public func busyPercent(since earlier: HostCPUTicks) -> Double? {
        guard total > earlier.total, busy >= earlier.busy else { return nil }
        let percent = Double(busy - earlier.busy) / Double(total - earlier.total) * 100
        return min(100, max(0, percent))
    }
}
