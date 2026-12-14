import Darwin
import Foundation

/// Always-on main-thread stall log (TC#39, TC#325): an off-main heartbeat that records each stall once,
/// with a content-free context snapshot, into its own small rotating log files.
///
/// Three kinds are logged: `stall` (the main thread stops answering a probe for `threshold`),
/// `busy` (its CPU share over the last `busyWindow` reaches 70 %, answering or not, so a spinning
/// hang can show both lines) and `stack` (when a stall lasts 10 s, one off-main `/usr/bin/sample`
/// capture per stall and per 10 min, bounded in size and rotated to at most five files).
/// Normal operation costs the main thread one empty block per `interval`; CPU time and counters are
/// read from the monitor's queue
/// and the context is captured there only when a line is written, so the provider must never touch
/// the main thread. Lines are written synchronously on that queue, without the Swift concurrency
/// pool, so a hang that blocks the pool is still logged. Mutable state is confined to `queue`.
public final class MainThreadStallMonitor: @unchecked Sendable {
    public typealias ContextProvider = @Sendable () -> [String: String]
    public typealias CPUClock = @Sendable () -> UInt64?
    /// Cumulative counters (body evaluations, received bytes), read off-main on every heartbeat.
    public typealias Counters = @Sendable () -> [String: Int]

    public static let category = "main-thread-stall"
    /// Subdirectory of the app's `Diagnostics` folder that holds the stall log.
    public static let directoryName = "MainThreadStalls"

    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.stall-diagnostics", qos: .utility)
    private let sampleQueue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.stall-sampler", qos: .utility)
    private let probeQueue: DispatchQueue
    private let interval: DispatchTimeInterval
    private let context: ContextProvider
    private let cpuClock: CPUClock
    private let counters: Counters
    private let stackSampling: MainThreadStackSampling
    private let startedAt = DispatchTime.now().uptimeNanoseconds
    private let files: DiagnosticLogFiles
    private let redactor = SensitiveValueRedactor()
    private let encoder: JSONEncoder
    private var detector: MainThreadStallDetector
    private var busyDetector: MainThreadBusyDetector
    private var sampleSequence = 0
    private var timer: DispatchSourceTimer?

    /// - Parameters:
    ///   - diagnosticsDirectory: the app's `Diagnostics` folder; the log lives in `directoryName` below it
    ///     (64 KiB per file, three archives, at most 256 KiB).
    ///   - probeQueue: the queue whose stalls are measured; `.main` in the app, injectable for tests.
    ///   - cpuClock: the measured thread's CPU time; the main thread's by default.
    public init(
        diagnosticsDirectory: URL,
        timing: MainThreadStallTiming = MainThreadStallTiming(),
        probeQueue: DispatchQueue = .main,
        cpuClock: @escaping CPUClock = MainThreadStallMonitor.mainThreadCPUClock(),
        counters: @escaping Counters = { [:] },
        stackSampling: MainThreadStackSampling = MainThreadStackSampling(),
        context: @escaping ContextProvider,
    ) throws {
        files = try DiagnosticLogFiles(
            directory: diagnosticsDirectory.appending(path: Self.directoryName, directoryHint: .isDirectory),
            maximumFileBytes: 65536,
            maximumArchives: 3,
        )
        detector = MainThreadStallDetector(thresholdNanoseconds: timing.stallThresholdNanoseconds)
        busyDetector = MainThreadBusyDetector(windowNanoseconds: timing.busyWindowNanoseconds)
        interval = .milliseconds(max(1, timing.intervalMilliseconds))
        self.probeQueue = probeQueue
        self.cpuClock = cpuClock
        self.counters = counters
        self.stackSampling = stackSampling
        self.context = context
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
    }

    deinit {
        timer?.cancel()
    }

    /// CPU time of the process's main thread, readable from any thread. The thread's port is taken
    /// on the main thread once (the app creates the monitor there; elsewhere it hops over once).
    public static func mainThreadCPUClock() -> CPUClock {
        let port = Thread.isMainThread ? mach_thread_self() : DispatchQueue.main.sync { mach_thread_self() }
        return {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            let seconds = UInt64(info.user_time.seconds) + UInt64(info.system_time.seconds)
            let micros = UInt64(info.user_time.microseconds) + UInt64(info.system_time.microseconds)
            return seconds * 1_000_000_000 + micros * 1000
        }
    }

    /// Runs `/usr/bin/sample <pid> <durationSeconds>` off-main into a temporary file, reading at most
    /// `maximumBytes + 1` bytes so callers can bound output without leaving `/tmp` files behind.
    public static func processStackSampler(
        durationSeconds: Int = 3,
        maximumBytes: Int = MainThreadStackSampling.defaultMaximumBytes,
        timeoutSeconds: Int = 15,
    ) -> MainThreadStackSampling.Sampler {
        let duration = max(1, durationSeconds)
        let readLimit = max(1, maximumBytes) + 1
        let timeout = max(duration + 5, timeoutSeconds)
        return { pid in
            let tempURL = FileManager.default.temporaryDirectory
                .appending(path: "tc-sample-\(pid)-\(UUID().uuidString).txt")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            process.arguments = [String(pid), String(duration), "-file", tempURL.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            do {
                try process.run()
            } catch {
                return nil
            }
            if finished.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
                process.terminate()
                _ = finished.wait(timeout: .now() + .seconds(2))
                return nil
            }
            guard process.terminationStatus == 0,
                  let handle = try? FileHandle(forReadingFrom: tempURL)
            else { return nil }
            defer { try? handle.close() }
            return try? handle.read(upToCount: readLimit)
        }
    }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
        }
    }

    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }
}

private extension MainThreadStallMonitor {
    static var now: UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    static func milliseconds(_ nanoseconds: UInt64) -> String {
        String(nanoseconds / 1_000_000)
    }

    func tick() {
        let now = Self.now
        sampleBusy(now: now)
        switch detector.tick(now: now) {
        case .wait:
            break
        case .sendProbe:
            probeQueue.async { [weak self] in
                let answeredAt = MainThreadStallMonitor.now
                guard let self else { return }
                queue.async { self.answered(at: answeredAt) }
            }
        case let .reportStall(waited):
            write(
                .warning,
                name: "stall",
                message: "Main thread unresponsive for at least \(Self.milliseconds(waited)) ms",
                metadata: ["waitedMs": Self.milliseconds(waited), "ongoing": "true"],
                withContext: true,
            )
        }
        if stackSampling.enabled,
           let waited = detector.takeStackSample(
               now: now,
               thresholdNanoseconds: stackSampling.thresholdNanoseconds,
               cooldownNanoseconds: stackSampling.cooldownNanoseconds,
           ) {
            sampleSequence += 1
            captureStack(waited: waited, sequence: sampleSequence)
        }
    }

    func sampleBusy(now: UInt64) {
        guard let cpu = cpuClock(), let busy = busyDetector.sample(wall: now, cpu: cpu, counters: counters()) else {
            return
        }
        let percent = Int((busy.cpuFraction * 100).rounded())
        var metadata = [
            "busyWindowMs": Self.milliseconds(busy.windowNanoseconds),
            "mainCpuPercent": String(percent),
        ]
        for (name, growth) in busy.counterGrowth {
            metadata["grew.\(name)"] = String(growth)
        }
        write(
            .warning,
            name: "busy",
            message: "Main thread at \(percent) % of a core over \(Self.milliseconds(busy.windowNanoseconds)) ms",
            metadata: metadata,
            withContext: true,
        )
    }

    func answered(at answeredAt: UInt64) {
        switch detector.probeAnswered(now: answeredAt) {
        case .inTime:
            return
        case let .recovered(duration):
            write(
                .notice,
                name: "recovered",
                message: "Main thread answered after \(Self.milliseconds(duration)) ms",
                metadata: ["stallMs": Self.milliseconds(duration)],
                withContext: false,
            )
        case let .lateStall(duration):
            // Captured after the stall: pointer and geometry may already have moved on.
            write(
                .warning,
                name: "stall",
                message: "Main thread was unresponsive for \(Self.milliseconds(duration)) ms",
                metadata: [
                    "waitedMs": Self.milliseconds(duration),
                    "stallMs": Self.milliseconds(duration),
                    "ongoing": "false",
                ],
                withContext: true,
            )
        }
    }

    func write(_ level: DiagnosticLevel, name: String, message: String, metadata: [String: String], withContext: Bool) {
        var values = withContext ? context() : [:]
        values.merge(metadata) { _, own in own }
        let threshold: UInt64 = switch name {
        case "busy": busyDetector.windowNanoseconds
        case "stack": stackSampling.thresholdNanoseconds
        default: detector.thresholdNanoseconds
        }
        values["thresholdMs"] = Self.milliseconds(threshold)
        values["uptimeS"] = String((Self.now - startedAt) / 1_000_000_000)
        let event = DiagnosticEvent(
            level: level, category: Self.category, name: name, message: message,
            metadata: redactor.redact(values),
        )
        guard var line = try? encoder.encode(event) else { return }
        line.append(0x0A)
        try? files.append(line: line)
    }

    func captureStack(waited: UInt64, sequence: Int) {
        let sampling = stackSampling
        let directory = files.directory
        let pid = ProcessInfo.processInfo.processIdentifier
        sampleQueue.async { [weak self] in
            guard let raw = sampling.sampler(pid), !raw.isEmpty else { return }
            let (data, truncated) = MainThreadStackSampling.boundedData(raw, limit: sampling.maximumBytes)
            guard let destination = MainThreadStackSampling.writeSampleFile(
                data, in: directory, sequence: sequence, maximumFiles: sampling.maximumFiles,
            ) else { return }
            self?.queue.async { [weak self] in
                self?.write(
                    .warning,
                    name: "stack",
                    message: "Captured main-thread stack sample after \(Self.milliseconds(waited)) ms",
                    metadata: [
                        "bytes": String(data.count),
                        "path": destination.path,
                        "truncated": String(truncated),
                        "waitedMs": Self.milliseconds(waited),
                    ],
                    withContext: false,
                )
            }
        }
    }
}
