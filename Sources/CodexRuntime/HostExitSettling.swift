import Darwin
import Foundation

/// The PTY host reaps an exited child only on its next maintenance tick (about 250–500 ms) and
/// lists it until then. A stop that already ended the process must not read that stale entry as
/// a still-running process. Only a kernel-confirmed exit (zombie or no such PID) waits, bounded,
/// for the host inventory to catch up; a live PID is returned at once, so every identity and
/// authorization check after this lookup keeps its strict meaning.
public enum HostExitSettling {
    public static func processIdentifier(
        attempts: Int = 40, interval: Duration = .milliseconds(50),
        lookup: @Sendable () async throws -> Int32?,
        hasExited: @Sendable (Int32) -> Bool = HostExitSettling.hasExited,
    ) async throws -> Int32? {
        var pid = try await lookup()
        var remaining = attempts
        while let current = pid, remaining > 0, hasExited(current) {
            try await Task.sleep(for: interval)
            remaining -= 1
            pid = try await lookup()
        }
        return pid
    }

    /// Whether the listed frontend is gone. A host may keep listing an exited child past the
    /// settling window until its next reap; that exited child is still stopped, so a lagging
    /// inventory must not turn a completed stop into a failure.
    public static func isReleased(
        attempts: Int = 40, interval: Duration = .milliseconds(50),
        lookup: @Sendable () async throws -> Int32?,
        hasExited: @Sendable (Int32) -> Bool = HostExitSettling.hasExited,
    ) async throws -> Bool {
        guard let pid = try await processIdentifier(
            attempts: attempts, interval: interval, lookup: lookup, hasExited: hasExited,
        ) else { return true }
        return hasExited(pid)
    }

    /// Ends a child the host signals by key. Another PID under the key is another process.
    public static func stopListedChild(
        _ pid: Int32, signals: [Int32] = [SIGTERM, SIGKILL], attempts: Int = 80, interval: Duration = .milliseconds(50),
        lookup: @escaping @Sendable () async throws -> Int32?, send: @Sendable (Int32) async throws -> Void,
        hasExited: @escaping @Sendable (Int32) -> Bool = HostExitSettling.hasExited,
    ) async throws -> Bool {
        for signal in signals {
            guard let listed = try await lookup() else { return true }
            guard listed == pid else { return false }
            try await send(signal)
            for _ in 0 ..< attempts {
                if try await isReleased(interval: interval, lookup: lookup, hasExited: hasExited) {
                    return true
                }
                try await Task.sleep(for: interval)
            }
        }
        return false
    }

    /// A host-listed PID cannot be reused before the host reaps it, so its zombie or absence
    /// proves that the listed child itself has exited.
    public static func hasExited(_ pid: Int32) -> Bool {
        guard pid > 0 else { return true }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return errno == ESRCH }
        return info.pbi_status == UInt32(SZOMB)
    }
}
