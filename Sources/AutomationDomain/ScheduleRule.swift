import Foundation

/// Wall-clock recurrence and elapsed intervals are deliberately different rules.
public enum ScheduleRule: Codable, Equatable, Sendable {
    case once(Date)
    case interval(seconds: Int, anchor: Date)
    case daily(hour: Int, minute: Int)
    /// Calendar weekday numbers: Sunday = 1 through Saturday = 7.
    case weekly(weekdays: [Int], hour: Int, minute: Int)
    case monthly(day: Int, hour: Int, minute: Int)

    public func validate(timeZoneID: String) throws {
        guard TimeZone(identifier: timeZoneID) != nil else {
            throw AutomationStoreError.invalidInput("Unbekannte Zeitzone.")
        }
        switch self {
        case let .once(date):
            guard validDate(date) else { throw invalidRule }
        case let .interval(seconds, anchor):
            guard seconds >= 60, validDate(anchor) else { throw invalidRule }
        case let .daily(hour, minute):
            try validateTime(hour, minute)
        case let .weekly(weekdays, hour, minute):
            try validateTime(hour, minute)
            guard !weekdays.isEmpty, weekdays.allSatisfy({ (1 ... 7).contains($0) }) else { throw invalidRule }
        case let .monthly(day, hour, minute):
            try validateTime(hour, minute)
            guard (1 ... 31).contains(day) else { throw invalidRule }
        }
    }

    /// Strictly after `date`; a repeated DST wall time fires only at its first occurrence.
    public func next(after date: Date, timeZoneID: String) throws -> Date? {
        try validate(timeZoneID: timeZoneID)
        guard date.timeIntervalSince1970.isFinite, let zone = TimeZone(identifier: timeZoneID) else {
            throw invalidRule
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return next(after: date, calendar: calendar)
    }

    private func next(after date: Date, calendar: Calendar) -> Date? {
        switch self {
        case let .once(instant):
            return instant > date ? instant : nil
        case let .interval(seconds, anchor):
            let interval = Double(seconds)
            let steps = max(0, floor(date.timeIntervalSince(anchor) / interval) + 1)
            let result = anchor.addingTimeInterval(steps * interval)
            return result.timeIntervalSince1970.isFinite ? result : nil
        case let .daily(hour, minute):
            return nextDate(calendar, date, DateComponents(hour: hour, minute: minute, second: 0))
        case let .weekly(weekdays, hour, minute):
            return Set(weekdays).compactMap {
                nextDate(calendar, date, DateComponents(hour: hour, minute: minute, second: 0, weekday: $0))
            }.min()
        case let .monthly(day, hour, minute):
            return nextMonthly(calendar, date, day: day, hour: hour, minute: minute)
        }
    }

    private func nextDate(_ calendar: Calendar, _ date: Date, _ components: DateComponents) -> Date? {
        calendar.nextDate(
            after: date, matching: components, matchingPolicy: .nextTime,
            repeatedTimePolicy: .first, direction: .forward,
        )
    }

    /// Find the next real month/day first, then resolve a missing DST time within that day.
    private func nextMonthly(_ calendar: Calendar, _ date: Date, day: Int, hour: Int, minute: Int) -> Date? {
        var month = calendar.dateInterval(of: .month, for: date)?.start
        for _ in 0 ..< 24 {
            guard let start = month else { return nil }
            if let days = calendar.range(of: .day, in: .month, for: start), days.contains(day),
               let targetDay = calendar.date(byAdding: .day, value: day - 1, to: start) {
                let beginning = calendar.startOfDay(for: targetDay).addingTimeInterval(-1)
                if let candidate = nextDate(calendar, beginning, DateComponents(hour: hour, minute: minute, second: 0)),
                   calendar.isDate(candidate, inSameDayAs: targetDay), candidate > date {
                    return candidate
                }
            }
            month = calendar.date(byAdding: .month, value: 1, to: start)
        }
        return nil
    }

    private func validateTime(_ hour: Int, _ minute: Int) throws {
        guard (0 ... 23).contains(hour), (0 ... 59).contains(minute) else { throw invalidRule }
    }

    private func validDate(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && abs(date.timeIntervalSince1970) < 253_402_300_800
    }

    private var invalidRule: AutomationStoreError {
        .invalidInput("Der Termin oder die Wiederholung ist ungültig.")
    }
}
