import Foundation

extension ScheduleRule {
    /// The last missed occurrence, computed without replaying an unbounded history.
    public func latest(onOrBefore date: Date, notBefore start: Date, timeZoneID: String) throws -> Date? {
        try validate(timeZoneID: timeZoneID)
        guard date >= start else { return nil }
        switch self {
        case let .once(instant):
            return instant >= start && instant <= date ? instant : nil
        case let .interval(seconds, anchor):
            let steps = floor(date.timeIntervalSince(anchor) / Double(seconds))
            guard steps >= 0 else { return nil }
            let candidate = anchor.addingTimeInterval(steps * Double(seconds))
            return candidate >= start && candidate <= date ? candidate : nil
        default:
            return try latestCalendar(date: date, start: start, timeZoneID: timeZoneID)
        }
    }

    private func latestCalendar(date: Date, start: Date, timeZoneID: String) throws -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID) ?? .gmt
        // Every supported wall-clock rule has an occurrence within three calendar months.
        guard let lower = calendar.date(byAdding: .month, value: -3, to: date) else { return nil }
        var cursor = max(lower, start.addingTimeInterval(-0.001))
        var latest: Date?
        for _ in 0 ..< 100 {
            guard let candidate = try next(after: cursor, timeZoneID: timeZoneID), candidate <= date else {
                return latest
            }
            latest = candidate
            cursor = candidate
        }
        return latest
    }
}
