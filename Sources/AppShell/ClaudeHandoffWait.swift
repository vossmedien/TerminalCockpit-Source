import Foundation
import SessionFeature

enum ClaudeHandoffWait {
    struct Probe: Equatable, Sendable {
        var isActive: Bool
        /// Seconds since the transcript was last written; nil when unknown.
        var lastWriteAge: TimeInterval?
        var pendingToolUse: Bool
        var usageLimited = false
        var hasQuestion = false
        var limitScreen = false
    }

    /// Limits and dialogs are waiting states, even if the transcript still holds an unfinished tool call.
    static func settles(_ probe: Probe) -> Bool {
        probe.usageLimited || probe.limitScreen || probe.hasQuestion || !probe.isActive
    }

    /// One log line: only the facts that decide the wait, never transcript content.
    static func describe(_ probe: Probe) -> String {
        let age = probe.lastWriteAge.map { "\(Int($0.rounded()))s" } ?? "unbekannt"
        return "claude handoff wait: active=\(probe.isActive) lastWrite=\(age) "
            + "pendingTool=\(probe.pendingToolUse) usageLimited=\(probe.usageLimited) "
            + "limitScreen=\(probe.limitScreen) question=\(probe.hasQuestion)"
    }

    /// Polls until the source turn is settled or the deadline passes.
    ///
    /// Clock and sleep are injected so the timeout path is testable without waiting five minutes.
    @MainActor
    static func wait(
        deadline: ContinuousClock.Instant,
        pollInterval: Duration = .milliseconds(750),
        now: () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onProbe: (Probe) -> Void = { _ in },
        probe: () async throws -> Probe,
    ) async throws {
        while true {
            try Task.checkCancellation()
            let current = try await probe()
            onProbe(current)
            if settles(current) {
                return
            }
            guard now() < deadline else {
                throw SessionHandoffError.waitTimedOut
            }
            try await sleep(pollInterval)
        }
    }
}
