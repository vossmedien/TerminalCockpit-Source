import Foundation

/// The chain of parent processes, used to find which session's CLI started an MCP helper.
public enum ProcessAncestry {
    public static func ancestors(of pid: Int32 = getpid(), limit: Int = 10) -> [Int32] {
        var result: [Int32] = []
        var current = pid
        while result.count < limit, let parent = parent(of: current), parent > 1 {
            result.append(parent)
            current = parent
        }
        return result
    }

    /// When the process started; background work a transcript names from before belongs to an
    /// earlier process and ended with it.
    public static func startDate(of pid: Int32) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    private static func parent(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
