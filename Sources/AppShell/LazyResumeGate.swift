import Foundation

actor LazyResumeGate {
    private let interval: Duration
    private let clock = ContinuousClock()
    private var nextStart: ContinuousClock.Instant?

    init(interval: Duration = .milliseconds(250)) {
        self.interval = interval
    }

    func waitForTurn() async throws {
        let now = clock.now
        if let nextStart, nextStart > now {
            try await clock.sleep(until: nextStart)
        }
        nextStart = clock.now.advanced(by: interval)
    }
}
