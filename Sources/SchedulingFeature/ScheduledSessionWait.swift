import AutomationDomain
import Foundation

/// A presentation value shared by sidebar and tile; callers supply an observed waiting/paused state.
public struct ScheduledSessionWait: Equatable, Sendable {
    public let scheduleID: UUID
    public let nextRunAt: Date

    public var title: String {
        let time = nextRunAt.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Wartet auf Zeitplan (\(time))", bundle: .main)
    }

    public static func resolve(
        actions: [ScheduledAction], target: ScheduledSessionTarget, isWaiting: Bool, now: Date,
    ) -> Self? {
        guard isWaiting else { return nil }
        return actions.compactMap { action -> Self? in
            guard action.status == .active, action.target == .session(target),
                  let next = action.nextRunAt, next > now,
                  action.endsAt.map({ $0 >= next }) ?? true else { return nil }
            return Self(scheduleID: action.id, nextRunAt: next)
        }.min { $0.nextRunAt < $1.nextRunAt }
    }

    public static func goalEndWarning(actions: [ScheduledAction], target: ScheduledSessionTarget) -> String? {
        let bound = actions.filter {
            $0.status == .active && $0.target == .session(target)
                && $0.sessionContext?.goalObjectiveSHA256 != nil
        }
        guard !bound.isEmpty else { return nil }
        let titles = bound.map(\.title).joined(separator: ", ")
        return String(
            localized: """
            Achtung: \(bound.count) Zeitpläne sind an dieses Goal gebunden (\(titles)). \
            Beim Zielende können sie ihre ursprüngliche Bindung verlieren.
            """,
            bundle: .main,
        )
    }
}
