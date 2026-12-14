import Darwin
import Foundation
import OSLog

/// Performance log points of reattaching (TC#84), in the style of `TerminalRendererMetrics`.
/// Read with `log show --predicate 'subsystem == "de.exampleorg.TerminalCockpit" &&
/// category == "Performance"' | grep attach`:
/// - `attach total= wait-ms= ms= visible= remaining=` once per attachment (queue wait, then
///   replay read, connect and attach request off the main actor);
/// - `attach-visible-ready since-launch-ms= attached=` whenever no shown local tile waits any more;
///   the first line after a launch is the time from process start until every shown tile is
///   attached;
/// - `attach-remote-open key= control-ms= ms= bytes= reattached=` once per answered remote open
///   (ADR 0063): until the control reply, and with the replay transfer;
/// - `attach-remote-feed key= ms= bytes=` from there until the last slice is queued for the parser.
@MainActor
enum TerminalAttachMetrics {
    nonisolated static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")
    private(set) static var attached = 0
    /// Replay bytes the attach handed to the parse queue instead of `dataReceived`.
    private(set) static var replayBytes = 0

    static func noteAttached(waited: Duration, took: Duration, visible: Bool, remaining: Int) {
        attached += 1
        logger.notice(
            """
            attach total=\(attached, privacy: .public) \
            wait-ms=\(milliseconds(waited), format: .fixed(precision: 1), privacy: .public) \
            ms=\(milliseconds(took), format: .fixed(precision: 1), privacy: .public) \
            visible=\(visible, privacy: .public) remaining=\(remaining, privacy: .public)
            """,
        )
    }

    static func noteVisibleAttached() {
        let sinceLaunch = processAge.map(milliseconds) ?? -1
        logger.notice(
            """
            attach-visible-ready \
            since-launch-ms=\(sinceLaunch, format: .fixed(precision: 1), privacy: .public) \
            attached=\(attached, privacy: .public)
            """,
        )
    }

    private(set) static var lastRemoteOpen: (key: String, total: Duration, bytes: Int)?
    private(set) static var lastRemoteFeed: (key: String, took: Duration, bytes: Int)?

    static func noteRemoteOpen(key: String, control: Duration, total: Duration, bytes: Int, reattached: Bool) {
        lastRemoteOpen = (key, total, bytes)
        logger.notice(
            """
            attach-remote-open key=\(key, privacy: .public) \
            control-ms=\(milliseconds(control), format: .fixed(precision: 1), privacy: .public) \
            ms=\(milliseconds(total), format: .fixed(precision: 1), privacy: .public) \
            bytes=\(bytes, privacy: .public) reattached=\(reattached, privacy: .public)
            """,
        )
    }

    static func noteRemoteFeed(key: String, took: Duration, bytes: Int) {
        lastRemoteFeed = (key, took, bytes)
        logger.notice(
            """
            attach-remote-feed key=\(key, privacy: .public) \
            ms=\(milliseconds(took), format: .fixed(precision: 1), privacy: .public) \
            bytes=\(bytes, privacy: .public)
            """,
        )
    }

    static func noteReplay(bytes: Int) {
        replayBytes += bytes
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    /// Time since this process started, from the kernel's start time.
    private static var processAge: Duration? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        var now = timeval()
        gettimeofday(&now, nil)
        let microseconds = (Int64(now.tv_sec) - Int64(start.tv_sec)) * 1_000_000
            + Int64(now.tv_usec) - Int64(start.tv_usec)
        return .microseconds(microseconds)
    }
}
