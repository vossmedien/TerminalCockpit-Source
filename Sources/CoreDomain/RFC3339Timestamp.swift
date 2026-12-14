import Foundation

/// Transcript and rollout timestamps (`2026-10-19T16:07:12.345Z`) parsed without ICU. Every
/// `ISO8601DateFormatter` parse clones the formatter and takes ICU's process-wide date-symbol
/// mutex, so concurrent transcript scans serialised on it (19.10.2026, build 1612: 1,456 samples in
/// `__psynch_mutexwait` under `NSISO8601DateFormatter.dateFromString`, app at 100–315 % CPU).
/// The fast path accepts exactly `YYYY-MM-DDTHH:MM:SS` with no or three fraction digits and `Z` or
/// `±HH:MM` from year 1900 (ICU switches to the Julian calendar before 1582), and yields the same
/// `Date` the formatter does (ICU keeps milliseconds). Any other shape or out-of-range field goes
/// to the formatter, so results never differ from it.
public enum RFC3339Timestamp {
    /// `(fractional ? formatter with fractional seconds : nil) ?? (wholeSeconds ? plain formatter : nil)`.
    public static func date(_ text: String, fractional: Bool = true, wholeSeconds: Bool = false) -> Date? {
        var text = text
        let fast = text.withUTF8 { Fields($0) }
        if let fast, fast.hasFraction ? fractional : wholeSeconds {
            return fast.date
        }
        // The fractional formatter rejects whole seconds (`RFC3339TimestampTests` compares it).
        if let fast, !fast.hasFraction, !wholeSeconds {
            return nil
        }
        return Fallback.shared.date(text, fractional: fractional, wholeSeconds: wholeSeconds)
    }

    private struct Fields {
        let hasFraction: Bool
        let date: Date

        init?(_ bytes: UnsafeBufferPointer<UInt8>) {
            guard bytes.count == 20 || bytes.count == 24 || bytes.count == 25 || bytes.count == 29,
                  bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54, bytes[13] == 0x3A, bytes[16] == 0x3A,
                  let year = Self.number(bytes, 0, 4), let month = Self.number(bytes, 5, 2),
                  let day = Self.number(bytes, 8, 2), let hour = Self.number(bytes, 11, 2),
                  let minute = Self.number(bytes, 14, 2), let second = Self.number(bytes, 17, 2),
                  year >= 1900, (1 ... 12).contains(month), day >= 1, day <= Self.days(month, year),
                  hour < 24, minute < 60, second < 60 else { return nil }
            var index = 19
            var milliseconds = 0
            hasFraction = bytes[index] == 0x2E
            if hasFraction {
                guard bytes.count >= 24, let fraction = Self.number(bytes, 20, 3) else { return nil }
                milliseconds = fraction
                index = 23
            }
            guard let offset = Self.offset(bytes, from: index) else { return nil }
            let days = Self.daysFromCivil(year, month, day)
            let seconds = ((days * 24 + hour) * 60 + minute) * 60 + second - offset
            // ICU's UDate is milliseconds; CoreFoundation divides by 1000 and shifts to 2001.
            let udate = Double(seconds * 1000 + milliseconds)
            date = Date(timeIntervalSinceReferenceDate: udate / 1000 - Date.timeIntervalBetween1970AndReferenceDate)
        }

        /// Seconds east of UTC; nil when the rest is neither `Z` nor `±HH:MM`.
        private static func offset(_ bytes: UnsafeBufferPointer<UInt8>, from index: Int) -> Int? {
            if bytes.count == index + 1 {
                return bytes[index] == 0x5A ? 0 : nil
            }
            guard bytes.count == index + 6, bytes[index] == 0x2B || bytes[index] == 0x2D, bytes[index + 3] == 0x3A,
                  let hours = number(bytes, index + 1, 2), let minutes = number(bytes, index + 4, 2),
                  hours < 24, minutes < 60 else { return nil }
            let seconds = (hours * 60 + minutes) * 60
            return bytes[index] == 0x2B ? seconds : -seconds
        }

        private static func number(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ count: Int) -> Int? {
            var value = 0
            for index in start ..< start + count {
                let digit = Int(bytes[index]) - 0x30
                guard (0 ... 9).contains(digit) else { return nil }
                value = value * 10 + digit
            }
            return value
        }

        private static func days(_ month: Int, _ year: Int) -> Int {
            switch month {
            case 2: year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
            case 4, 6, 9, 11: 30
            default: 31
            }
        }

        /// Days since 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant's `days_from_civil`).
        private static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
            let shifted = month <= 2 ? year - 1 : year
            let era = (shifted >= 0 ? shifted : shifted - 399) / 400
            let yearOfEra = shifted - era * 400
            let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            return era * 146_097 + dayOfEra - 719_468
        }
    }

    /// Rare shapes only; one lock keeps the shared formatters safe across threads.
    private final class Fallback: @unchecked Sendable {
        static let shared = Fallback()
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()

        private let whole = ISO8601DateFormatter()

        func date(_ text: String, fractional allowsFraction: Bool, wholeSeconds: Bool) -> Date? {
            lock.withLock {
                (allowsFraction ? fractional.date(from: text) : nil) ?? (wholeSeconds ? whole.date(from: text) : nil)
            }
        }
    }
}
