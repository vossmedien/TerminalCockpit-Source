import Foundation

/// How Claude Code 2.1.28x reports a usage limit it hit, and when that limit resets:
/// "You've hit your session limit · resets 11pm (Europe/Berlin)", "You've hit your weekly limit ·
/// resets Oct 5 at 10am (Europe/Berlin)", the same for the Opus, Sonnet, Fable or fast limit, the
/// older "You've hit your usage limit. Try again at 5pm", and the notice "Usage limit reached ·
/// continuing automatically at 11pm".
enum ClaudeUsageLimitNotice {
    /// A reply Claude Code wrote because a limit stopped the turn: "You've hit your … limit" and, only as
    /// the CLI's own synthetic reply, the model-limit wording "You've reached your Fable limit" (TC#118
    /// review: the goal driver kept asking a goal that wording paused to go on before the reset). A model
    /// may well write "You've reached your API rate limit" itself; that is no usage limit.
    static func isLimitReply(_ text: String, synthetic: Bool = false) -> Bool {
        (text.hasPrefix("You've hit your") || synthetic && text.hasPrefix("You've reached your"))
            && text.contains("limit")
    }

    /// An API account's answer without credit, turn after turn. No limit: nothing resets it, so it
    /// neither holds a session nor starts a limit switch (user decision 1.11.2026, ADR 0055 point 21).
    static func isCreditRefusal(_ text: String) -> Bool {
        text.hasPrefix("Credit balance is too low")
    }

    /// A subscription Claude Code may not use, turn after turn (TC#165, 2.1.332, wacht-nbg 27.11.2026): "Claude
    /// Code can't use your Claude subscription, usually because a payment is past due · Pay or renew at …",
    /// written as a synthetic reply with `error` "oauth_org_not_allowed" (HTTP 403). Nothing resets it but a
    /// payment, so the account counts as unusable like one without credit.
    static func isSubscriptionRefusal(_ text: String, error: String? = nil) -> Bool {
        let text = text.replacingOccurrences(of: "\u{2019}", with: "'")
        return error == "oauth_org_not_allowed" || text.hasPrefix("Claude Code can't use your Claude subscription")
            || text.contains("payment is past due")
    }

    /// The notice after such a reply; "Usage limit reached again" too.
    static func isLimitNotice(_ text: String) -> Bool {
        text.hasPrefix("Usage limit reached")
    }

    /// The five-hour window; a weekly limit holds for up to a week.
    static let sessionWindow: TimeInterval = 5 * 3600
    static let weekWindow: TimeInterval = 7 * 86400

    /// When the limit resets: the time the text names, read in its time zone from when it was
    /// written, else at the latest when its window ends. Nil without a date to count from.
    static func resetDate(of text: String, writtenAt: Date?) -> Date? {
        guard let writtenAt else { return nil }
        if let named = namedReset(in: text, writtenAt: writtenAt) {
            return named
        }
        let short = ["session limit", "usage limit", "fast limit"].contains { text.contains($0) }
        return writtenAt.addingTimeInterval(short ? sessionWindow : weekWindow)
    }

    private static let markers = ["resets ", "Try again at ", "continuing automatically at "]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// The reset the text names, if it names one.
    static func namedReset(in text: String, writtenAt: Date) -> Date? {
        guard let marker = markers.lazy.compactMap({ text.range(of: $0) }).first else { return nil }
        var phrase = String(text[marker.upperBound...].prefix { $0 != "·" && !$0.isNewline })
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        var calendar = Calendar(identifier: .gregorian)
        if let open = phrase.firstIndex(of: "("), let close = phrase.lastIndex(of: ")"), open < close {
            calendar.timeZone = TimeZone(identifier: String(phrase[phrase.index(after: open) ..< close]))
                ?? calendar.timeZone
            phrase = phrase[..<open].trimmingCharacters(in: .whitespaces)
        }
        if phrase == "tomorrow" {
            return calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: writtenAt))
        }
        let parts = phrase.components(separatedBy: " at ")
        guard let time = clock(parts.last ?? "") else { return nil }
        guard parts.count == 2 else {
            // A time alone lies within the next day.
            return calendar.nextDate(
                after: writtenAt.addingTimeInterval(-60), matching: time, matchingPolicy: .nextTime,
            )
        }
        return day(parts[0], time: time, calendar: calendar, writtenAt: writtenAt)
    }

    /// "11pm", "5:10am", "10 AM".
    private static func clock(_ text: String) -> DateComponents? {
        let lower = text.lowercased().replacingOccurrences(of: " ", with: "")
        guard let suffix = ["am", "pm"].first(where: lower.hasSuffix) else { return nil }
        let pieces = lower.dropLast(2).split(separator: ":", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(pieces.count), let hour = Int(pieces[0]), (1 ... 12).contains(hour) else { return nil }
        let minute = pieces.count == 2 ? Int(pieces[1]) : 0
        guard let minute, (0 ..< 60).contains(minute) else { return nil }
        return DateComponents(hour: hour % 12 + (suffix == "pm" ? 12 : 0), minute: minute)
    }

    /// "Oct 5" or "Oct 5, 2027": this year's, unless that lies well before the notice.
    private static func day(_ text: String, time: DateComponents, calendar: Calendar, writtenAt: Date) -> Date? {
        let words = text.replacingOccurrences(of: ",", with: "").split(separator: " ")
        guard words.count >= 2, let month = months.firstIndex(of: String(words[0].prefix(3))),
              let dayOfMonth = Int(words[1])
        else { return nil }
        let written = calendar.component(.year, from: writtenAt)
        let year = words.count > 2 ? Int(words[2]) ?? written : written
        var components = time
        components.year = year
        components.month = month + 1
        components.day = dayOfMonth
        guard let date = calendar.date(from: components) else { return nil }
        if words.count == 2, date < writtenAt.addingTimeInterval(-86400) {
            return calendar.date(byAdding: .year, value: 1, to: date)
        }
        return date
    }
}
