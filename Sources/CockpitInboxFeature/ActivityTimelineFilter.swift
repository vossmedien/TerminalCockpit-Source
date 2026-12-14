import Foundation

/// The history's filter: kind (Jev decisions with their own switch), project, period, search and, for the
/// session history column, one session. The default shows every kind, Jev included, over all time.
public struct ActivityTimelineFilter: Equatable, Sendable {
    public enum Period: Equatable, Sendable {
        case today, lastSevenDays, lastThirtyDays, all
        /// Half-open like the presets: `start` included, `end` excluded (pass the next day's start).
        case custom(DateInterval)

        /// The covered interval relative to `now`; `nil` means unbounded.
        public func interval(now: Date, calendar: Calendar) -> DateInterval? {
            let startOfToday = calendar.startOfDay(for: now)
            let days: Int
            switch self {
            case .all: return nil
            case let .custom(interval): return interval
            case .today: days = 0
            case .lastSevenDays: days = 6
            case .lastThirtyDays: days = 29
            }
            let start = calendar.date(byAdding: .day, value: -days, to: startOfToday) ?? startOfToday
            let end = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now
            return DateInterval(start: start, end: max(start, end))
        }
    }

    public var kinds: Set<ActivityTimelineKind>
    /// Project names; `nil` means every project.
    public var projects: Set<String>?
    public var period: Period
    public var search: String
    public var sessionID: String?

    public init(
        kinds: Set<ActivityTimelineKind> = Set(ActivityTimelineKind.allCases), projects: Set<String>? = nil,
        period: Period = .all, search: String = "", sessionID: String? = nil,
    ) {
        self.kinds = kinds
        self.projects = projects
        self.period = period
        self.search = search
        self.sessionID = sessionID
    }

    public var showsJevDecisions: Bool {
        get { kinds.contains(.jevDecision) }
        set { set(.jevDecision, visible: newValue) }
    }

    public mutating func set(_ kind: ActivityTimelineKind, visible: Bool) {
        if visible {
            kinds.insert(kind)
        } else {
            kinds.remove(kind)
        }
    }

    /// Whether the filter differs from the default, for a "reset" affordance.
    public var isNarrowed: Bool {
        self != Self(sessionID: sessionID)
    }

    public func admits(_ event: ActivityTimelineEvent, now: Date, calendar: Calendar) -> Bool {
        guard kinds.contains(event.kind) else { return false }
        if let projects, !projects.contains(event.project) {
            return false
        }
        if let sessionID, event.sessionID != sessionID {
            return false
        }
        if let interval = period.interval(now: now, calendar: calendar),
           event.at < interval.start || event.at >= interval.end {
            return false
        }
        return event.matches(search: search)
    }
}
