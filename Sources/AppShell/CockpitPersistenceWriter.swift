import Dispatch
import Foundation
import os

/// Collects changed regions and writes them on its own queue, never on the caller's thread.
///
/// A changed region waits for one quiet second; under steady changes it is written at the latest
/// five seconds after its first unsaved change (Orca's profile writer, TC#85). An urgent region is
/// written before `writeNow` returns, in order with the pending ones, so nothing older overtakes it.
/// A failed write keeps its region pending and is retried with the next change or deadline.
final class CockpitPersistenceWriter: @unchecked Sendable {
    struct Timing: Equatable, Sendable {
        var debounce: TimeInterval = 1
        var maximumDelay: TimeInterval = 5
    }

    let timing: Timing
    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.persistence", qos: .utility)
    private let lock = NSLock()
    private var pending: Set<String> = []
    private var firstChange: DispatchTime?
    private var timer: DispatchSourceTimer?
    private let write: (String) -> Bool

    /// `write` stores the region's current content and reports whether it reached the disk; it runs
    /// on the writer's queue only.
    init(timing: Timing = Timing(), write: @escaping (String) -> Bool) {
        self.timing = timing
        self.write = write
    }

    deinit {
        timer?.cancel()
    }

    /// The regions still waiting for their write, for tests and diagnostics.
    var pendingRegions: Set<String> {
        lock.withLock { pending }
    }

    /// Marks a region changed; the write follows after the quiet second or the five-second bound.
    func markChanged(_ region: String) {
        lock.withLock {
            pending.insert(region)
            let now = DispatchTime.now()
            let first = firstChange ?? now
            firstChange = first
            let quiet = now + timing.debounce
            let bound = first + timing.maximumDelay
            scheduleLocked(min(quiet, bound))
        }
    }

    /// Writes one region now, on the writer's queue, and waits for the result.
    @discardableResult
    func writeNow(_ region: String) -> Bool {
        queue.sync {
            lock.withLock {
                pending.remove(region)
                if pending.isEmpty {
                    firstChange = nil
                }
            }
            return store([region])
        }
    }

    /// Writes every pending region now and waits: the app's quit and an explicit `synchronize`.
    @discardableResult
    func flush() -> Bool {
        queue.sync { drain() }
    }

    private func drain() -> Bool {
        let regions = lock.withLock {
            let taken = pending
            pending = []
            firstChange = nil
            return taken
        }
        return store(regions)
    }

    /// Writes the regions; a failed one becomes pending again for the next attempt.
    private func store(_ regions: Set<String>) -> Bool {
        let failed = regions.sorted().filter { !write($0) }
        guard !failed.isEmpty else { return true }
        Self.logger.error("persistence regions not written: \(failed.count, privacy: .public)")
        for region in failed {
            markChanged(region)
        }
        return false
    }

    /// Moves the one timer: later while changes keep coming, never past the bound of the first one.
    private func scheduleLocked(_ next: DispatchTime) {
        let timer = timer ?? makeTimerLocked()
        timer.schedule(deadline: next, leeway: .milliseconds(50))
    }

    private func makeTimerLocked() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            _ = self?.drain()
        }
        timer.resume()
        self.timer = timer
        return timer
    }

    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "persistence")
}
