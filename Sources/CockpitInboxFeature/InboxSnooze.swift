import Foundation

/// How long the user puts an open question off: "Zurückstellen" for one hour, four hours or until
/// tomorrow morning (user, 26.11.2026). Putting off answers nothing and approves nothing.
public enum InboxSnoozeOption: String, CaseIterable, Codable, Sendable {
    case oneHour
    case fourHours
    case tomorrowMorning

    /// The hour "bis morgen 08:00" ends at.
    public static let morningHour = 8

    /// When the question comes back, on the wall clock: a Mac asleep meanwhile finds it due on waking.
    /// "Tomorrow morning" is the next 08:00 after `now`; asked after midnight that is the same day's.
    public func until(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .oneHour: return now.addingTimeInterval(60 * 60)
        case .fourHours: return now.addingTimeInterval(4 * 60 * 60)
        case .tomorrowMorning:
            let morning = DateComponents(hour: Self.morningHour, minute: 0, second: 0)
            return calendar.nextDate(after: now, matching: morning, matchingPolicy: .nextTime)
                ?? now.addingTimeInterval(12 * 60 * 60)
        }
    }
}

/// The questions put off, by a stable key of the question, with the moment each comes back. Plain
/// data: the app keeps it across restarts and decides what a key stands for.
public struct InboxSnoozeLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var until: Date
        public var snoozedAt: Date

        public init(until: Date, snoozedAt: Date) {
            self.until = until
            self.snoozedAt = snoozedAt
        }
    }

    /// An entry whose question never showed again is dropped this long after it was due.
    public static let staleAfter: TimeInterval = 7 * 24 * 60 * 60

    public private(set) var entries: [String: Entry] = [:]

    public init(entries: [String: Entry] = [:]) {
        self.entries = entries
    }

    public mutating func snooze(_ key: String, until: Date, now: Date) {
        entries[key] = Entry(until: until, snoozedAt: now)
    }

    /// The moment a key comes back, while it is still put off at `now`.
    public func until(_ key: String, now: Date) -> Date? {
        entries[key].map(\.until).flatMap { $0 > now ? $0 : nil }
    }

    /// Answered anywhere, closed, or brought back by hand: the key is no longer put off.
    @discardableResult
    public mutating func end(_ key: String) -> Bool {
        entries.removeValue(forKey: key) != nil
    }

    /// Ends every key `isGone` names with its entry. Returns whether any was put off.
    @discardableResult
    public mutating func end(where isGone: (String, Entry) -> Bool) -> Bool {
        let before = entries.count
        entries = entries.filter { !isGone($0.key, $0.value) }
        return entries.count != before
    }

    /// The keys due at `now` among those still `open`, each taken out so it comes back exactly once.
    /// A due key whose question is not open now waits for it (a restart reads sessions later), unless
    /// it is stale.
    public mutating func takeDue(open: Set<String>, now: Date) -> [String] {
        let due = entries.filter { $0.value.until <= now }
        var taken: [String] = []
        for (key, entry) in due {
            if open.contains(key) {
                taken.append(key)
                entries[key] = nil
            } else if now.timeIntervalSince(entry.until) > Self.staleAfter {
                entries[key] = nil
            }
        }
        return taken.sorted()
    }
}
