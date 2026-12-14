import Foundation

/// The general history (Signal README, Entscheidung 1–3): every row newest first, grouped by day, filtered,
/// with key figures and the chain task → decision → completion → release of one delegation.
public struct ActivityTimeline: Equatable, Sendable {
    public struct Day: Equatable, Sendable, Identifiable {
        public let day: Date
        public let events: [ActivityTimelineEvent]

        public var id: Date {
            day
        }
    }

    /// Every row, newest first; rows with the same ID are kept once.
    public let events: [ActivityTimelineEvent]

    public init(sources: ActivityTimelineSources) {
        self.init(events: sources.events)
    }

    public init(events: [ActivityTimelineEvent]) {
        var seen = Set<String>()
        let unique = events.filter { seen.insert($0.id).inserted }
        self.events = Self.joined(unique).sorted {
            $0.at == $1.at ? $0.id < $1.id : $0.at > $1.at
        }
    }

    /// The project names present, for the project filter.
    public var projects: [String] {
        Set(events.map(\.project)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func filtered(
        _ filter: ActivityTimelineFilter, now: Date = Date(), calendar: Calendar = .current,
    ) -> [ActivityTimelineEvent] {
        events.filter { filter.admits($0, now: now, calendar: calendar) }
    }

    /// The filtered rows by calendar day, newest day first.
    public func days(
        _ filter: ActivityTimelineFilter, now: Date = Date(), calendar: Calendar = .current,
    ) -> [Day] {
        let rows = filtered(filter, now: now, calendar: calendar)
        let grouped = Dictionary(grouping: rows) { calendar.startOfDay(for: $0.at) }
        return grouped.keys.sorted(by: >).map { Day(day: $0, events: grouped[$0] ?? []) }
    }

    /// The chain of one delegation, independent of the filter.
    public func chain(delegationID: String) -> ActivityTimelineChain {
        ActivityTimelineChain(
            delegationID: delegationID, events: events.filter { $0.delegationIDs.contains(delegationID) },
        )
    }

    public func metrics(
        _ filter: ActivityTimelineFilter, now: Date = Date(), calendar: Calendar = .current,
    ) -> ActivityTimelineMetrics {
        ActivityTimelineMetrics(rows: filtered(filter, now: now, calendar: calendar))
    }

    /// Rows without their own delegation adopt the delegations of rows sharing a reference, e.g. a
    /// release through a completion's branch or a Jev verdict through the task that applied it.
    private static func joined(_ events: [ActivityTimelineEvent]) -> [ActivityTimelineEvent] {
        var owners: [String: Set<String>] = [:]
        for event in events where !event.delegationIDs.isEmpty {
            for reference in event.references {
                owners[reference, default: []].formUnion(event.delegationIDs)
            }
        }
        return events.map { event in
            guard event.delegationIDs.isEmpty else { return event }
            var joined = event
            joined.delegationIDs = event.references.reduce(into: Set<String>()) {
                $0.formUnion(owners[$1] ?? [])
            }.sorted()
            return joined
        }
    }
}

/// One delegation's way through the Cockpit, in the order the history explains it.
public struct ActivityTimelineChain: Equatable, Sendable {
    public struct Step: Equatable, Sendable, Identifiable {
        public let kind: ActivityTimelineKind
        /// Oldest first; empty while the step has not happened.
        public let events: [ActivityTimelineEvent]

        public var id: ActivityTimelineKind {
            kind
        }

        public var isReached: Bool {
            !events.isEmpty
        }
    }

    /// The kinds a chain shows, open steps included; messages are not a step.
    public static let stepKinds = ActivityTimelineKind.filterOrder.filter { $0 != .message }

    public let delegationID: String
    public let steps: [Step]

    init(delegationID: String, events: [ActivityTimelineEvent]) {
        self.delegationID = delegationID
        let oldestFirst = events.sorted { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
        steps = Self.stepKinds.map { kind in
            Step(kind: kind, events: oldestFirst.filter { $0.kind == kind })
        }
    }

    /// The last reached step, the chain's current state.
    public var current: Step? {
        steps.last(where: \.isReached)
    }
}

/// Key figures over the filtered rows.
public struct ActivityTimelineMetrics: Equatable, Sendable {
    public let total: Int
    public let counts: [ActivityTimelineKind: Int]
    public let completionResults: [ActivityTimelineResult: Int]
    /// Tasks in view whose worker may still report.
    public let runningTasks: Int
    public let deliveredReleases: Int

    init(rows: [ActivityTimelineEvent]) {
        total = rows.count
        counts = rows.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 }
        completionResults = rows.filter { $0.kind == .completion }.reduce(into: [:]) {
            if let result = $1.result {
                $0[result, default: 0] += 1
            }
        }
        runningTasks = rows.count { $0.kind == .task && $0.result == .pending }
        deliveredReleases = rows.count { $0.kind == .release && $0.result == .delivered }
    }

    public func count(_ kind: ActivityTimelineKind) -> Int {
        counts[kind] ?? 0
    }
}
