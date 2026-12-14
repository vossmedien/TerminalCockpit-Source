import Foundation
import Observation

/// One-shot `withObservationTracking` registrations of a memo: each computation gets a generation,
/// and only the latest one may act on a change. Change handlers may run on any thread; the retained
/// count also covers obsolete registrations, so a leak of them shows in tests.
final class ObservationGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    private var retained = 0

    func next() -> Int {
        lock.withLock {
            value &+= 1
            retained += 1
            return value
        }
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.withLock { value == generation }
    }

    func release() {
        lock.withLock { retained -= 1 }
    }

    var retainedCount: Int {
        lock.withLock { retained }
    }
}

/// Whether the inputs one computation read changed since. `onChange` runs in the writer's `willSet`:
/// it only marks the value stale, it never computes or writes observed state there.
final class ObservationStaleness: @unchecked Sendable {
    private let lock = NSLock()
    private var stale = false
    private let generations: ObservationGeneration
    private let generation: Int

    init(_ generations: ObservationGeneration) {
        self.generations = generations
        generation = generations.next()
    }

    deinit {
        generations.release()
    }

    var isStale: Bool {
        lock.withLock { stale }
    }

    var isCurrent: Bool {
        generations.isCurrent(generation)
    }

    func mark() {
        lock.withLock { stale = true }
    }
}

/// A private observed pulse read inside every tracked computation: bumping it before the next one
/// ends the previous one-shot registration. Its generation is obsolete by then, so the ended
/// registration neither marks nor schedules anything. An enclosing `withObservationTracking` (a
/// SwiftUI body) receives the pulse too, so every bump evaluates the bodies that computed again;
/// `CockpitSessionFactsStore`, which several bodies compute through in one transaction, therefore
/// bumps at most once per main-actor turn.
@Observable
final class ObservationTrackingReset {
    var revision = 0
}
