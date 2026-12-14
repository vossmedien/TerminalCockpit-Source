import Foundation

/// Only the native error immediately above an idle composer authorizes a retry. Mentions in
/// assistant output, old errors followed by another reply, and running turns do not.
enum CodexModelCapacityError {
    static let message = "Selected model is at capacity. Please try a different model."

    enum Assessment: String {
        case current, turnRunning, composerMissing, errorMissing, messageMismatch
    }

    static func isCurrent(in screen: String) -> Bool {
        assessment(in: screen) == .current
    }

    /// Fixed diagnostic codes only; never retain the screen or a provider's arbitrary error text.
    static func assessment(in screen: String) -> Assessment {
        guard !screen.localizedCaseInsensitiveContains("esc to interrupt") else { return .turnRunning }
        let lines = screen.components(separatedBy: .newlines).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard let composer = lines.lastIndex(where: { $0.hasPrefix("›") }) else { return .composerMissing }
        guard let error = lines[..<composer].lastIndex(where: { $0.hasPrefix("■ ") }) else { return .errorMissing }
        let text = ([String(lines[error].dropFirst(2))] + lines[(error + 1) ..< composer])
            .filter { !$0.isEmpty }.joined(separator: " ")
        // The terminal snapshot inserts a newline at every row, including a hard-wrapped word.
        // Keep the exact native message and error/composer fences; ignore only layout whitespace.
        return text.filter { !$0.isWhitespace } == message.filter { !$0.isWhitespace } ? .current : .messageMismatch
    }
}

/// At most three observations per native identity: initial, first live renderer, first bound
/// waiting cache. Losing readiness never rearms logging; the existing loop supplies every sample.
struct CodexModelCapacityObservation {
    private var identity: String?
    private var sawLiveScreen = false
    private var sawWaiting = false

    mutating func shouldRecord(identity: String, liveScreen: Bool, waitingAvailable: Bool) -> Bool {
        let first = self.identity != identity
        if first {
            self = Self()
            self.identity = identity
        }
        let improved = liveScreen && !sawLiveScreen || waitingAvailable && !sawWaiting
        sawLiveScreen = sawLiveScreen || liveScreen
        sawWaiting = sawWaiting || waitingAvailable
        return first || improved
    }
}

/// Bounded retries per live session identity. An uncertain send ends the episode: it must
/// never be repeated merely because the old error remains visible after a redraw.
struct CodexModelCapacityRetry {
    static let delays: [TimeInterval] = [30, 60, 120]
    private(set) var attempts = 0
    private(set) var stopped = false
    private var due: Date?
    private var absentSince: Date?
    private(set) var observedAt: Date?
    private var inFlight = false

    mutating func observe(error: Bool, lastUserKey: Date?, now: Date) -> Bool {
        if !error {
            absentSince = absentSince ?? now
            if !inFlight, now.timeIntervalSince(absentSince ?? now) >= 60 {
                self = Self()
            }
            return false
        }
        absentSince = nil
        if let observedAt, let lastUserKey, lastUserKey >= observedAt {
            stopped = true
        }
        guard !stopped, !inFlight, attempts < Self.delays.count else { return false }
        if due == nil {
            observedAt = now
            due = now.addingTimeInterval(Self.delays[attempts])
        }
        return now >= (due ?? .distantFuture)
    }

    mutating func begin() {
        inFlight = true
    }

    mutating func finish(confirmed: Bool, now: Date) {
        inFlight = false
        attempts += 1
        stopped = !confirmed || attempts >= Self.delays.count
        due = stopped ? nil : now.addingTimeInterval(Self.delays[attempts])
    }

    mutating func stop() {
        inFlight = false
        stopped = true
    }
}
