import Foundation

public struct ClaudeUsageSnapshot: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public let usedPercent: Double
        public let resetsAt: Date?

        public var remainingPercent: Double {
            max(0, 100 - usedPercent)
        }

        /// After its reset the share is unknown until Claude reports again: it neither holds nor
        /// frees the account. A window without a reported reset keeps applying.
        public func applies(at now: Date) -> Bool {
            resetsAt.map { $0 > now } ?? true
        }
    }

    public let fiveHour: Window?
    public let sevenDay: Window?
    /// Weekly windows of single models from `/usage`, keyed by the name Claude prints, e.g.
    /// "Fable" for "Current week (Fable)". Shown beside the plan's windows, never instead of them.
    public let modelWeeks: [String: Window]
    /// Conservative freshness of the included windows. A merged reset may come from an older
    /// status line without making the confirmed percentage look older.
    public let capturedAt: Date

    public init(fiveHour: Window?, sevenDay: Window?, modelWeeks: [String: Window] = [:], capturedAt: Date) {
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.modelWeeks = modelWeeks
        self.capturedAt = capturedAt
    }

    public init?(json: Data, capturedAt: Date) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let limits = object["rate_limits"] as? [String: Any]
        else { return nil }
        let fiveHour = Self.window(limits["five_hour"])
        let sevenDay = Self.window(limits["seven_day"])
        guard fiveHour != nil || sevenDay != nil else { return nil }
        self.init(fiveHour: fiveHour, sevenDay: sevenDay, capturedAt: capturedAt)
    }

    /// `/usage` is JSON whose `result` field contains these human-readable lines.
    public init?(usageText: String, capturedAt: Date) {
        let lines = usageText.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        func window(named label: String) -> Window? {
            lines.first { $0.hasPrefix(label + ": ") }
                .flatMap { Self.usageWindow(String($0.dropFirst(label.count + 2)), capturedAt: capturedAt) }
        }
        var modelWeeks: [String: Window] = [:]
        let prefix = "Current week ("
        for line in lines where line.hasPrefix(prefix) {
            guard let close = line.range(of: "): ") else { continue }
            let name = String(line[line.index(line.startIndex, offsetBy: prefix.count) ..< close.lowerBound])
            guard !name.isEmpty, name != "all models", modelWeeks[name] == nil,
                  let week = Self.usageWindow(String(line[close.upperBound...]), capturedAt: capturedAt)
            else { continue }
            modelWeeks[name] = week
        }
        let session = window(named: "Current session")
        let week = window(named: "Current week (all models)")
        guard session != nil || week != nil || !modelWeeks.isEmpty else { return nil }
        self.init(fiveHour: session, sevenDay: week, modelWeeks: modelWeeks, capturedAt: capturedAt)
    }

    /// Choose each window's newer percentage. An older reset is used only if the same percentage
    /// was observed. A passed reset is kept, so readers see the window as reset (pending a new
    /// report) instead of an old share without a date (19.10.2026: that read as still used up).
    public func merged(with other: Self) -> Self {
        let (newer, older) = capturedAt >= other.capturedAt ? (self, other) : (other, self)
        // Model weeks come from `/usage` only; keeping one must not age the status line's windows.
        let retainsOlderWindow = (newer.fiveHour == nil && older.fiveHour != nil)
            || (newer.sevenDay == nil && older.sevenDay != nil)
        let names = Set(newer.modelWeeks.keys).union(older.modelWeeks.keys)
        let modelWeeks = names.reduce(into: [String: Window]()) { result, name in
            result[name] = Self.merge(newer.modelWeeks[name], older.modelWeeks[name])
        }
        return Self(
            fiveHour: Self.merge(newer.fiveHour, older.fiveHour),
            sevenDay: Self.merge(newer.sevenDay, older.sevenDay),
            modelWeeks: modelWeeks,
            capturedAt: retainsOlderWindow ? older.capturedAt : newer.capturedAt,
        )
    }

    private static func merge(_ newer: Window?, _ older: Window?) -> Window? {
        guard let newer else { return older }
        let fallback = newer.resetsAt == nil && newer.usedPercent == older?.usedPercent ? older?.resetsAt : nil
        return Window(usedPercent: newer.usedPercent, resetsAt: newer.resetsAt ?? fallback)
    }

    /// "11% used · resets Sep 24 at 7:10pm (Europe/Berlin)", the part after a line's label.
    private static func usageWindow(_ text: String, capturedAt: Date) -> Window? {
        let pieces = text.components(separatedBy: " · ")
        guard let percentage = pieces.first, percentage.hasSuffix("% used"),
              let used = Double(percentage.dropLast("% used".count)),
              used.isFinite, (0 ... 100).contains(used)
        else { return nil }
        let reset = pieces.dropFirst().first.flatMap { part in
            part.hasPrefix("resets ") ? usageReset(String(part.dropFirst(7)), capturedAt: capturedAt) : nil
        }
        return Window(usedPercent: used, resetsAt: reset)
    }

    static func window(_ value: Any?) -> Window? {
        guard let object = value as? [String: Any],
              let used = (object["used_percentage"] as? NSNumber)?.doubleValue,
              used.isFinite, (0 ... 100).contains(used)
        else { return nil }
        let reset: Date? = if let seconds = (object["resets_at"] as? NSNumber)?.doubleValue,
                              seconds.isFinite {
            Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds)
        } else if let text = object["resets_at"] as? String {
            Self.isoDate(text)
        } else {
            nil
        }
        return Window(usedPercent: used, resetsAt: reset)
    }

    private static func isoDate(_ text: String) -> Date? {
        ClaudeTranscriptDate.parse(text, allowsWholeSeconds: true)
    }

    private static func usageReset(_ text: String, capturedAt: Date) -> Date? {
        guard text.hasSuffix(")"), let open = text.lastIndex(of: "("),
              let zone =
              TimeZone(identifier: String(text[text.index(after: open) ..< text.index(before: text.endIndex)]))
        else { return nil }
        let components = String(text[..<open]).trimmingCharacters(in: .whitespaces)
            .components(separatedBy: " at ")
        guard components.count == 2 else { return nil }
        let date = components[0].split(separator: " ")
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard date.count == 2, let monthIndex = months.firstIndex(of: String(date[0])),
              let day = Int(date[1]), (1 ... 31).contains(day) else { return nil }
        let clock = components[1]
        let suffix = clock.suffix(2).lowercased()
        guard suffix == "am" || suffix == "pm" else { return nil }
        let time = clock.dropLast(2).split(separator: ":", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(time.count), let hour = Int(time[0]), (1 ... 12).contains(hour),
              let minute = time.count == 2 ? Int(time[1]) : 0,
              time.count == 1 || time[1].count == 2, (0 ... 59).contains(minute) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let currentYear = calendar.component(.year, from: capturedAt)
        let hour24 = hour % 12 + (suffix == "pm" ? 12 : 0)
        for year in [currentYear, currentYear + 1] {
            let parts = DateComponents(
                timeZone: zone,
                year: year,
                month: monthIndex + 1,
                day: day,
                hour: hour24,
                minute: minute,
            )
            guard let candidate = calendar.date(from: parts) else { continue }
            let actual = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: candidate)
            guard actual.year == year, actual.month == monthIndex + 1, actual.day == day,
                  actual.hour == hour24, actual.minute == minute else { continue }
            if candidate > capturedAt, candidate.timeIntervalSince(capturedAt) <= 8 * 24 * 3600 {
                return candidate
            }
        }
        return nil
    }
}
