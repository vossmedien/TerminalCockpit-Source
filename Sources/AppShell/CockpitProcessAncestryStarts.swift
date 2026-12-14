import Foundation
import ProjectFeature

/// The start date of each running Claude tile's process, read once per PID (TC#81 E5d). The Claude pass
/// built its targets twice per tick and asked the kernel each time for every tile (1909: `sysctl` 27 of
/// the slot's 223 main-thread samples), although a process never changes its start.
/// A new PID is a new key; `retain` drops every PID no running tile holds any more, so an ended process
/// leaves with the next pass. A PID reused within one pass would need the kernel to hand out the same
/// number again within seconds, which macOS's ascending PID allocation does not do.
@MainActor
enum CockpitProcessAncestryStarts {
    private static var starts: [Int32: Date] = [:]
    /// Kernel reads so far; a test reads it to prove one read per PID.
    private(set) static var reads = 0

    static func startDate(of pid: Int32, read: (Int32) -> Date? = ProcessAncestry.startDate(of:)) -> Date? {
        if let start = starts[pid] {
            return start
        }
        reads += 1
        // A process that is gone has no start; that answer is not kept, the next pass asks again.
        let start = read(pid)
        starts[pid] = start
        return start
    }

    static func retain(_ pids: Set<Int32>) {
        starts = starts.filter { pids.contains($0.key) }
    }
}
