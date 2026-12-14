import Foundation

/// What a regularly ending app leaves for its successor while its hold was released
/// (`planned-restart.json`, ADR 0059). A crash, a kill or an end under the hold leaves none.
public struct LaunchHoldPlannedEnd: Codable, Equatable, Sendable {
    public var endedAt: Date

    public init(endedAt: Date = Date()) {
        self.endedAt = endedAt
    }
}

/// When a launch began and whether its hold was released (`previous-launch.json`): the next launch
/// tells a single unplanned end of a released run from a crash loop or from a run that stayed held.
public struct LaunchHoldLaunchRecord: Codable, Equatable, Sendable {
    public var launchedAt: Date
    /// Set once the run's hold was released; a run that ended under the hold restores nothing.
    public var released: Bool

    public init(launchedAt: Date, released: Bool = false) {
        self.launchedAt = launchedAt
        self.released = released
    }
}

/// Planned restart or not (ADR 0059): only a regular end of a released run, followed by this launch
/// within the window, restores the released state. After an unplanned end (crash, kill, power loss: the
/// launch marker cannot tell them apart) the launch restores by itself when the ended run was released
/// and began at least `crashLoopWindow` before it (user decision 20.11.2026, ADR 0059 addendum).
/// Everything else keeps the hold for a decision.
public enum LaunchHoldPlannedRestart {
    /// End and start belong together; a build swap takes well under a minute.
    public static let window: TimeInterval = 10 * 60
    /// A run that crashed this soon after its own launch may crash again: its successor asks.
    public static let crashLoopWindow: TimeInterval = 10 * 60

    public enum Verdict: Equatable, Sendable {
        case restore
        /// Why the hold stays: `unplanned_end`, `crash_loop`, `held_run`, `no_planned_end`, `too_old`, `clock`.
        case hold(String)
    }

    /// `previousLaunch`: the run that ended unplanned; unknown keeps the hold (`unplanned_end`), and so
    /// does a run whose own hold was never released (`held_run`), e.g. after "Sicher öffnen".
    public static func verdict(
        _ end: LaunchHoldPlannedEnd?, previousLaunchCrashed: Bool, launchedAt: Date,
        previousLaunch: LaunchHoldLaunchRecord? = nil,
    ) -> Verdict {
        if previousLaunchCrashed {
            guard let previousLaunch else { return .hold("unplanned_end") }
            guard previousLaunch.released else { return .hold("held_run") }
            let ran = launchedAt.timeIntervalSince(previousLaunch.launchedAt)
            guard ran >= -5 else { return .hold("clock") }
            return ran >= crashLoopWindow ? .restore : .hold("crash_loop")
        }
        guard let end else { return .hold("no_planned_end") }
        let age = launchedAt.timeIntervalSince(end.endedAt)
        // A mark from the future is a changed clock, not a restart; a few seconds cover rounding.
        guard age >= -5 else { return .hold("clock") }
        return age <= window ? .restore : .hold("too_old")
    }
}
