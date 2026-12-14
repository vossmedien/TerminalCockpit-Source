import Foundation

/// Synchronous snapshot of the existing stop generation for actor-owned storage boundaries.
final class CockpitGlobalStopStorageFence: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    private var stopped = true

    func publish(generation: UUID, stopped: Bool) {
        lock.withLock {
            self.generation = generation
            self.stopped = stopped
        }
    }

    func require(generation: UUID?) throws {
        try lock.withLock {
            guard !stopped else { throw CockpitGlobalStopPolicyError.workBlocked }
            guard generation == self.generation else { throw CockpitGlobalStopPolicyError.stalePermit }
        }
    }
}
