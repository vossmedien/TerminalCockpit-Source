import Foundation
import ProjectFeature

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
