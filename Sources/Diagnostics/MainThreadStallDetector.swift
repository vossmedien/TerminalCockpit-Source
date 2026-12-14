import Foundation

/// Decides, from an off-main heartbeat, when the main thread counts as stalled.
///
/// The monitor ticks on its own queue and sends at most one probe to the main thread at a time. A
/// probe that waits at least `thresholdNanoseconds` is one stall: it is reported exactly once, no
/// matter how many further ticks pass, and only the probe's answer starts the next stall. A probe
/// answered above the threshold before a tick noticed it is still reported, as a late stall. A pure
/// value, so the threshold and the once-per-stall rule are testable without a run loop.
public struct MainThreadStallDetector: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        /// A probe is pending below the threshold, or its stall was already reported.
        case wait
        /// No probe is pending: send one to the main thread now.
        case sendProbe
        /// The pending probe crossed the threshold: record this stall once, it is still going on.
        case reportStall(waitedNanoseconds: UInt64)
    }

    public enum Answer: Sendable, Equatable {
        /// Answered below the threshold.
        case inTime
        /// A reported stall ended after this whole duration.
        case recovered(stallNanoseconds: UInt64)
        /// A stall ended before any tick reported it: record it once, already over.
        case lateStall(stallNanoseconds: UInt64)
    }

    public let thresholdNanoseconds: UInt64
    private var probeSentAt: UInt64?
    private var reported = false
    private var stackSampled = false
    private var lastStackSampleAt: UInt64?

    public init(thresholdNanoseconds: UInt64) {
        self.thresholdNanoseconds = max(1, thresholdNanoseconds)
    }

    /// One heartbeat at `now` (monotonic nanoseconds).
    public mutating func tick(now: UInt64) -> Step {
        guard let sent = probeSentAt else {
            probeSentAt = now
            return .sendProbe
        }
        let waited = now >= sent ? now - sent : 0
        guard !reported, waited >= thresholdNanoseconds else { return .wait }
        reported = true
        return .reportStall(waitedNanoseconds: waited)
    }

    /// The main thread ran the pending probe at `now`.
    public mutating func probeAnswered(now: UInt64) -> Answer {
        guard let sent = probeSentAt else { return .inTime }
        let wasReported = reported
        probeSentAt = nil
        reported = false
        stackSampled = false
        let waited = now >= sent ? now - sent : 0
        if wasReported {
            return .recovered(stallNanoseconds: waited)
        }
        return waited >= thresholdNanoseconds ? .lateStall(stallNanoseconds: waited) : .inTime
    }

    /// Returns the ongoing stall duration once when it reaches `thresholdNanoseconds` and at least
    /// `cooldownNanoseconds` have passed since the previous capture.
    public mutating func takeStackSample(
        now: UInt64,
        thresholdNanoseconds: UInt64,
        cooldownNanoseconds: UInt64,
    ) -> UInt64? {
        guard let sent = probeSentAt, !stackSampled else { return nil }
        let waited = now >= sent ? now - sent : 0
        guard waited >= max(1, thresholdNanoseconds) else { return nil }
        if let last = lastStackSampleAt, now < last || now - last < cooldownNanoseconds {
            return nil
        }
        stackSampled = true
        lastStackSampleAt = now
        return waited
    }
}

/// Decides when the main thread carries a sustained load without blocking: it keeps answering
/// probes while a re-rendering or feedback loop burns most of a core. Fed with the main thread's CPU
/// time and a set of activity counters per heartbeat; once the CPU share over the last `window`
/// reaches `enterFraction` it is reported once, with the counters' growth over that window, and it
/// is reported again only after the share fell below `exitFraction`.
public struct MainThreadBusyDetector: Sendable {
    public struct Report: Sendable, Equatable {
        public let windowNanoseconds: UInt64
        public let cpuFraction: Double
        /// How much each counter grew over the window.
        public let counterGrowth: [String: Int]
    }

    private struct Sample {
        let wall: UInt64
        let cpu: UInt64
        let counters: [String: Int]
    }

    public let windowNanoseconds: UInt64
    public let enterFraction: Double
    public let exitFraction: Double
    private var samples: [Sample] = []
    private var reported = false

    public init(windowNanoseconds: UInt64, enterFraction: Double = 0.7, exitFraction: Double = 0.5) {
        self.windowNanoseconds = max(1, windowNanoseconds)
        self.enterFraction = min(max(enterFraction, 0.1), 1)
        self.exitFraction = min(max(exitFraction, 0), self.enterFraction)
    }

    /// One heartbeat with the wall clock, the main thread's accumulated CPU time (nanoseconds) and
    /// cumulative activity counters. Returns a report once per busy period.
    public mutating func sample(wall: UInt64, cpu: UInt64, counters: [String: Int] = [:]) -> Report? {
        if let last = samples.last, wall <= last.wall || cpu < last.cpu {
            samples.removeAll()
        }
        samples.append(Sample(wall: wall, cpu: cpu, counters: counters))
        // Keep the newest sample that is at least a whole window old as the window's start.
        while samples.count > 2, wall - samples[1].wall >= windowNanoseconds {
            samples.removeFirst()
        }
        guard let first = samples.first, wall - first.wall >= windowNanoseconds else { return nil }
        let span = wall - first.wall
        let fraction = Double(cpu - first.cpu) / Double(span)
        if reported {
            if fraction < exitFraction {
                reported = false
            }
            return nil
        }
        guard fraction >= enterFraction else { return nil }
        reported = true
        let growth = counters.reduce(into: [String: Int]()) { result, entry in
            result[entry.key] = entry.value - (first.counters[entry.key] ?? 0)
        }
        return Report(windowNanoseconds: span, cpuFraction: fraction, counterGrowth: growth)
    }
}

/// Timing thresholds and heartbeat interval for `MainThreadStallMonitor`.
public struct MainThreadStallTiming: Sendable, Equatable {
    public let stallThresholdNanoseconds: UInt64
    public let busyWindowNanoseconds: UInt64
    public let intervalMilliseconds: Int

    public init(
        stallThresholdNanoseconds: UInt64 = 2_000_000_000,
        busyWindowNanoseconds: UInt64 = 30_000_000_000,
        intervalMilliseconds: Int = 500,
    ) {
        self.stallThresholdNanoseconds = stallThresholdNanoseconds
        self.busyWindowNanoseconds = busyWindowNanoseconds
        self.intervalMilliseconds = intervalMilliseconds
    }
}

/// Policy and sampler for capturing a process stack sample during a prolonged main-thread stall.
public struct MainThreadStackSampling: Sendable {
    public typealias Sampler = @Sendable (_ pid: Int32) -> Data?

    public static let defaultThresholdNanoseconds: UInt64 = 10_000_000_000
    public static let defaultCooldownNanoseconds: UInt64 = 600_000_000_000
    public static let defaultMaximumBytes = 512 * 1024
    public static let defaultMaximumFiles = 5

    public let enabled: Bool
    public let thresholdNanoseconds: UInt64
    public let cooldownNanoseconds: UInt64
    public let maximumBytes: Int
    public let maximumFiles: Int
    public let sampler: Sampler

    public init(
        enabled: Bool = true,
        thresholdNanoseconds: UInt64 = defaultThresholdNanoseconds,
        cooldownNanoseconds: UInt64 = defaultCooldownNanoseconds,
        maximumBytes: Int = defaultMaximumBytes,
        maximumFiles: Int = defaultMaximumFiles,
        sampler: @escaping Sampler = MainThreadStallMonitor.processStackSampler(),
    ) {
        self.enabled = enabled
        self.thresholdNanoseconds = max(1, thresholdNanoseconds)
        self.cooldownNanoseconds = cooldownNanoseconds
        self.maximumBytes = max(1, maximumBytes)
        self.maximumFiles = max(1, maximumFiles)
        self.sampler = sampler
    }

    public static let disabled = MainThreadStackSampling(enabled: false, sampler: { _ in nil })

    static func boundedData(_ data: Data, limit: Int) -> (data: Data, truncated: Bool) {
        let cap = max(1, limit)
        guard data.count > cap else { return (data, false) }
        let marker = Data("\n[truncated]\n".utf8)
        guard cap > marker.count else { return (Data(data.prefix(cap)), true) }
        var result = Data(data.prefix(cap - marker.count))
        result.append(marker)
        return (result, true)
    }

    static func writeSampleFile(_ data: Data, in directory: URL, sequence: Int, maximumFiles: Int) -> URL? {
        let destination = directory
            .appending(path: "stack-\(sampleTimestamp(Date()))-\(String(format: "%06d", sequence)).txt")
        do {
            try data.write(to: destination, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            return nil
        }
        rotateSampleFiles(in: directory, keeping: maximumFiles)
        return destination
    }

    static func rotateSampleFiles(in directory: URL, keeping maximumFiles: Int) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        let samples = entries.filter { $0.hasPrefix("stack-") && $0.hasSuffix(".txt") }.sorted()
        let excess = samples.count - max(1, maximumFiles)
        guard excess > 0 else { return }
        for name in samples.prefix(excess) {
            try? fileManager.removeItem(at: directory.appending(path: name))
        }
    }

    private static func sampleTimestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let parts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond],
            from: date,
        )
        let millis = (parts.nanosecond ?? 0) / 1_000_000
        return String(
            format: "%04d%02d%02d-%02d%02d%02d%03d",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0, millis,
        )
    }
}
