import Dispatch
import Foundation
import OSLog

/// Logs main-queue stalls (ADR 0043, AC-F5): while the app is active, a utility timer enqueues one
/// block on the main queue every 100 ms and measures how long it waited. A wait of at least 250 ms is
/// one log line `hang ms=…` (category Performance), read by `Scripts/perf-responsiveness.py`. At most
/// one probe is in flight, so a long stall is one line. Ceilings: a stall that began before the probe
/// was enqueued is under-reported by at most the interval; an inactive app is not watched, so the
/// probe adds no wake-ups at rest in the background.
public final class MainQueueStallWatchdog: @unchecked Sendable {
    public static let shared = MainQueueStallWatchdog()

    private static let interval: DispatchTimeInterval = .milliseconds(100)
    private static let reportNanoseconds: UInt64 = 250_000_000
    private let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")
    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.stall-watchdog", qos: .utility)
    // Owned by `queue`.
    private var timer: DispatchSourceTimer?
    private var probeInFlight = false

    private init() {}

    /// Watches while `active`; the owner passes the app's active state.
    public func setActive(_ active: Bool) {
        queue.async { [self] in
            guard active else {
                timer?.cancel()
                timer = nil
                return
            }
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .milliseconds(10))
            source.setEventHandler { [weak self] in self?.probe() }
            timer = source
            source.resume()
        }
    }

    private func probe() {
        guard !probeInFlight else { return }
        probeInFlight = true
        let sent = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [self] in
            let waited = DispatchTime.now().uptimeNanoseconds - sent
            queue.async { [self] in
                probeInFlight = false
                guard waited >= Self.reportNanoseconds else { return }
                logger.notice("hang ms=\(waited / 1_000_000, privacy: .public)")
            }
        }
    }
}
