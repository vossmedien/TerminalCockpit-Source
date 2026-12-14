import AppKit
import PerformanceSupport

/// Always-on, content-free responsiveness probes of the running app (ADR 0043). Started once
/// before the UI; the stall watchdog follows the app's active state, the input-latency probe lives
/// with the terminal view.
@MainActor
public enum CockpitPerformanceProbes {
    private static var observers: [NSObjectProtocol] = []

    public static func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let watchdog = MainQueueStallWatchdog.shared
        observers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                watchdog.setActive(true)
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
                watchdog.setActive(false)
            },
        ]
    }
}
