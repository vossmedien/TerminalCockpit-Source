import Darwin
import Dispatch
import Foundation

public struct HostMemorySample: Equatable, Sendable {
    public enum Pressure: String, Sendable {
        case unknown, normal, warning, critical
    }

    public var capturedAt: Date
    public var pressureObservedAt: Date?
    public var pressure: Pressure
    public var physicalMemoryBytes: UInt64?
    public var availableMemoryBytes: UInt64?
    public var compressedBytes: UInt64?
    public var swapUsedBytes: UInt64?
}

/// Event-driven native memory pressure source with TTL-cached on-demand VM refresh (0 Hz at idle).
public final class HostMemorySignals: @unchecked Sendable {
    public static let defaultCacheTTL: TimeInterval = 2

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.memory-pressure", qos: .utility)
    private let cacheTTL: TimeInterval
    private let clock: @Sendable () -> Date
    private let reader: @Sendable () -> HostMemorySample
    private let handler: (@Sendable () -> Void)?
    private var sample = HostMemorySample(capturedAt: .distantPast, pressure: .unknown)
    #if os(macOS)
        private let source: any DispatchSourceMemoryPressure
    #endif

    public convenience init(onChange: (@Sendable () -> Void)? = nil) {
        self.init(
            onChange: onChange,
            cacheTTL: Self.defaultCacheTTL,
            clock: Date.init,
            reader: Self.readNative,
        )
    }

    package init(
        onChange: (@Sendable () -> Void)? = nil,
        cacheTTL: TimeInterval = HostMemorySignals.defaultCacheTTL,
        clock: @escaping @Sendable () -> Date = Date.init,
        reader: @escaping @Sendable () -> HostMemorySample = HostMemorySignals.readNative,
    ) {
        handler = onChange
        self.cacheTTL = max(0, cacheTTL)
        self.clock = clock
        self.reader = reader
        #if os(macOS)
            source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                receive(source.data, notifyAsync: true)
            }
            source.activate()
        #endif
    }

    deinit {
        #if os(macOS)
            source.cancel()
        #endif
    }

    /// Returns the cached sample while within `cacheTTL`, refreshing on-demand when stale.
    public func snapshot() -> HostMemorySample {
        let current = lock.withLock { sample }
        if isFresh(current) {
            return current
        }
        let (updated, changed) = queue.sync { () -> (HostMemorySample, Bool) in
            let latest = lock.withLock { sample }
            if isFresh(latest) {
                return (latest, false)
            }
            return refreshLocked()
        }
        if changed {
            handler?()
        }
        return updated
    }

    /// A manual admission refresh runs on the sampler queue, including its initial observation.
    public func refreshedSnapshot() -> HostMemorySample {
        let (updated, changed) = queue.sync { refreshLocked() }
        if changed {
            handler?()
        }
        return updated
    }

    #if os(macOS)
        /// Dispatch delivers a bit mask; combined events conservatively retain the worst level.
        @discardableResult
        package func receive(
            _ events: DispatchSource.MemoryPressureEvent,
            notifyAsync: Bool = false,
        ) -> HostMemorySample {
            let pressure: HostMemorySample.Pressure = events.contains(.critical) ? .critical
                : events.contains(.warning) ? .warning : events.contains(.normal) ? .normal : .unknown
            let metrics = reader()
            let now = clock()
            let received = lock.withLock {
                sample = metrics
                sample.pressure = pressure
                sample.pressureObservedAt = pressure == .unknown ? nil : now
                sample.capturedAt = now
                return sample
            }
            if let handler {
                if notifyAsync {
                    DispatchQueue.global(qos: .utility).async(execute: handler)
                } else {
                    handler()
                }
            }
            return received
        }
    #endif

    private func isFresh(_ candidate: HostMemorySample) -> Bool {
        let age = clock().timeIntervalSince(candidate.capturedAt)
        return age >= 0 && age < cacheTTL
    }

    private func refreshLocked() -> (HostMemorySample, Bool) {
        let next = reader()
        return lock.withLock {
            let changed = sample.pressure != next.pressure
            sample = next
            return (next, changed)
        }
    }

    package static func readNative() -> HostMemorySample {
        var result = HostMemorySample(capturedAt: Date(), pressure: .unknown)
        #if os(macOS)
            var pressure: Int32 = 0
            var size = MemoryLayout.size(ofValue: pressure)
            if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0) == 0,
               size == MemoryLayout<Int32>.size {
                result.pressure = pressure == 4 ? .critical : pressure == 2 ? .warning
                    : pressure == 1 ? .normal : .unknown
                result.pressureObservedAt = result.pressure == .unknown ? nil : result.capturedAt
            }
            result.physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory
            readVM(into: &result)
            var swap = xsw_usage()
            size = MemoryLayout.size(ofValue: swap)
            if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
                result.swapUsedBytes = swap.xsu_used
            }
        #endif
        return result
    }

    #if os(macOS)
        private static func readVM(into result: inout HostMemorySample) {
            var statistics = vm_statistics64()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: statistics) / MemoryLayout<integer_t>.size)
            let host = mach_host_self()
            defer { mach_port_deallocate(mach_task_self_, host) }
            let status = withUnsafeMutablePointer(to: &statistics) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    host_statistics64(host, HOST_VM_INFO64, $0, &count)
                }
            }
            guard status == KERN_SUCCESS else { return }
            let pageSize = UInt64(getpagesize())
            // Speculative pages are already included in free_count; do not add them twice.
            result.availableMemoryBytes = (UInt64(statistics.free_count) + UInt64(statistics.inactive_count)) * pageSize
            result.compressedBytes = UInt64(statistics.compressor_page_count) * pageSize
        }
    #endif
}
