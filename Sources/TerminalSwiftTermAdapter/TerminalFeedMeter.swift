import Synchronization

/// Process-wide count of terminal output bytes fed into Cockpit terminal views. Content-free and
/// lock-free, so the main-thread stall log can read the feed rate off-main.
public enum TerminalFeedMeter {
    private static let received = Atomic<Int>(0)

    /// Bytes received since launch.
    public static var receivedBytes: Int {
        received.load(ordering: .relaxed)
    }

    static func add(_ count: Int) {
        received.add(count, ordering: .relaxed)
    }
}
