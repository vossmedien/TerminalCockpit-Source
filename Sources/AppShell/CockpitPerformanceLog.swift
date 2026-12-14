import Foundation
import OSLog
import Synchronization

/// One `perf-rates` line per minute in the Performance log category (TC#77): body evaluations per
/// second for each region and the question loop's slot runs in the window. The cost is one timer
/// wakeup a minute that reads the existing atomic counters; no sampling, nothing leaves the Mac.
enum CockpitPerformanceLog {
    struct Reading: Equatable {
        var counts: [String: Int]
        var uptime: TimeInterval
    }

    static let interval: TimeInterval = 60
    /// Body counters reported as a rate per second, in line order.
    static let rateNames = ["body.root", "body.workspace", "body.sidebar", "body.canvas"]
    /// Reported as the count within the window.
    static let slotRunsName = CockpitStallDiagnostics.questionSlotRuns.name

    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")
    private static let timer = Mutex<DispatchSourceTimer?>(nil)
    private static let lastReading = Mutex<Reading?>(nil)

    /// Starts the minute timer once per process; later calls change nothing.
    static func startOnce() {
        timer.withLock { current in
            guard current == nil else { return }
            lastReading.withLock { $0 = reading() }
            let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            source.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(5))
            source.setEventHandler { logWindow() }
            source.resume()
            current = source
        }
    }

    private static func reading() -> Reading {
        Reading(counts: CockpitStallDiagnostics.counters(), uptime: ProcessInfo.processInfo.systemUptime)
    }

    private static func logWindow() {
        let now = reading()
        guard let previous = lastReading.withLock({ last -> Reading? in
            defer { last = now }
            return last
        }) else { return }
        // The window's most expensive loop slots by summed wall time (TC#81), e.g. ` loop.slotMs=delegations:1234`.
        let text = line(previous: previous, current: now) + CockpitSlotTimings.windowField()
            + CockpitSessionArchive.windowField()
        logger.notice("\(text, privacy: .public)")
    }

    /// `perf-rates window=60s body.root=0.42/s body.workspace=… body.sidebar=… body.canvas=… loop.slotRuns=12`
    static func line(previous: Reading, current: Reading) -> String {
        let seconds = max(current.uptime - previous.uptime, 1)
        func delta(_ name: String) -> Int {
            max((current.counts[name] ?? 0) - (previous.counts[name] ?? 0), 0)
        }
        var parts = ["perf-rates window=\(Int(seconds.rounded()))s"]
        for name in rateNames {
            parts.append("\(name)=" + String(format: "%.2f", Double(delta(name)) / seconds) + "/s")
        }
        parts.append("\(slotRunsName)=\(delta(slotRunsName))")
        return parts.joined(separator: " ")
    }
}
