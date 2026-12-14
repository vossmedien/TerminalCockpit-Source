import Foundation

enum UsageResetFormatter {
    /// One formatter for every sidebar help text: a new one per body evaluation cost ~3 % of the
    /// main thread at rest (sample of build 1615). Formatting is thread-safe; it is never mutated.
    private static let scheduledFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "EEE, dd.MM., HH:mm"
        return formatter
    }()

    static func scheduled(_ date: Date) -> String {
        scheduledFormatter.string(from: date)
    }

    /// The same for `clock` in the user's zone and language: the sidebar caption still built one per
    /// body (sample of build 1616: ~1 % of the main thread at rest).
    private static let clockFormatter = clockFormatter(timeZone: .autoupdatingCurrent, locale: .autoupdatingCurrent)

    /// Without a zone or language: the user's, from the shared formatter.
    static func clock(_ date: Date, timeZone: TimeZone? = nil, locale: Locale? = nil) -> String {
        guard timeZone != nil || locale != nil else {
            return clockFormatter.string(from: date)
        }
        return clockFormatter(
            timeZone: timeZone ?? .autoupdatingCurrent, locale: locale ?? .autoupdatingCurrent,
        ).string(from: date)
    }

    private static func clockFormatter(timeZone: TimeZone, locale: Locale) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE HH:mm"
        return formatter
    }
}
