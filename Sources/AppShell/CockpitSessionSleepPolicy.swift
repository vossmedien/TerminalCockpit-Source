import CoreDomain
import Foundation
import SessionFeature

/// The stage 3 rest interval, stored next to the existing auto-sleep switch. Default 20 minutes.
enum CockpitSessionSleepQuietPeriod {
    static let key = "cockpit.sessions.sleep-quiet-minutes"
    static let defaultMinutes = Int(SessionSleepEligibility.defaultQuietPeriod / 60)
    static let choices = [10, 20, 30, 45, 60, 120]
    /// A value written outside the picker still applies within these bounds; anything else falls back.
    static let accepted = 5 ... 240

    static func minutes(_ defaults: UserDefaults = .cockpit) -> Int {
        (defaults.object(forKey: key) as? Int).flatMap { accepted.contains($0) ? $0 : nil } ?? defaultMinutes
    }

    static func interval(_ defaults: UserDefaults = .cockpit) -> TimeInterval {
        TimeInterval(minutes(defaults) * 60)
    }
}

/// A delivery or schedule retries a wake at most once a minute per session; the resume itself is exclusive.
@MainActor
enum CockpitSleepWakeThrottle {
    static let interval: TimeInterval = 60
    private static var lastAttempt: [SessionID: Date] = [:]

    static func claim(_ id: SessionID, now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(lastAttempt[id] ?? .distantPast) >= interval else { return false }
        lastAttempt[id] = now
        return true
    }

    static func reset() {
        lastAttempt = [:]
    }
}
