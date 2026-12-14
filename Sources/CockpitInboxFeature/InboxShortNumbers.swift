import Foundation

/// The short number `Q<n>` of an open inbox entry (TC#226): global over all projects, counted up and never given
/// again. Every number below `next` was given once, so a number the open set no longer lists is closed, never free
/// for another entry; an answer to it is refused, never redirected. The ledger keeps an entry's number while it is
/// listed and for `retention` after, so an entry that comes back (snoozed, rewritten) keeps it.
public struct InboxShortNumbers: Codable, Equatable, Sendable {
    public struct Assignment: Codable, Equatable, Sendable {
        public let number: Int
        public var listedAt: Date
    }

    /// The next number to give; every number below it was given.
    public private(set) var next: Int
    public private(set) var assigned: [String: Assignment]

    public static let retention: TimeInterval = 7 * 86400
    /// `listedAt` is refreshed at most this often, so a quiet pass writes nothing.
    static let refresh: TimeInterval = 3600

    public init(next: Int = 1, assigned: [String: Assignment] = [:]) {
        self.next = max(1, next)
        self.assigned = assigned
    }

    public static func label(_ number: Int) -> String {
        "Q\(number)"
    }

    /// `Q33`, `q33`, `TC-Q33` or `33`; nil for anything else.
    public static func number(_ text: String) -> Int? {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        if rest.hasPrefix("TC-") {
            rest = rest.dropFirst(3)
        }
        if rest.hasPrefix("Q") {
            rest = rest.dropFirst()
        }
        guard !rest.isEmpty, rest.count <= 9, rest.allSatisfy(\.isASCII), let value = Int(rest), value > 0
        else { return nil }
        return value
    }

    /// Gives each entry its number, a new one to an entry not seen before in list order, and forgets those
    /// unlisted for longer than `retention`. The entries come back with `shortID` set.
    public mutating func number(_ entries: [InboxDecisionEntry], now: Date) -> [InboxDecisionEntry] {
        let listed = Set(entries.map(\.eventID))
        assigned = assigned.filter {
            listed.contains($0.key) || now.timeIntervalSince($0.value.listedAt) < Self.retention
        }
        return entries.map { entry in
            var numbered = entry
            if var known = assigned[entry.eventID] {
                if now.timeIntervalSince(known.listedAt) >= Self.refresh {
                    known.listedAt = now
                    assigned[entry.eventID] = known
                }
                numbered.shortID = Self.label(known.number)
            } else {
                assigned[entry.eventID] = Assignment(number: next, listedAt: now)
                numbered.shortID = Self.label(next)
                next += 1
            }
            return numbered
        }
    }

    /// Never below a number the last published list shows or counted (`shortIDNext`): a ledger lost after its
    /// list was written gives no number twice.
    /// The lowest number still free by everything known: the ledger, and every list published so far.
    public static func floor(ledger: InboxShortNumbers?, published: [InboxDecisionSnapshot]) -> Int {
        var bound = InboxShortNumbers()
        bound.next = ledger?.next ?? 1
        published.forEach { bound.keepAbove($0) }
        return bound.next
    }

    public mutating func keepAbove(_ snapshot: InboxDecisionSnapshot?) {
        let shown = snapshot?.entries.compactMap { $0.shortID.flatMap(Self.number) }.max() ?? 0
        next = max(next, shown + 1, snapshot?.shortIDNext ?? 1)
    }

    public enum Resolution: Equatable, Sendable {
        case open(InboxDecisionEntry)
        /// Given once, no longer open.
        case closed
        /// Never given.
        case unknown
    }

    /// What a typed number names in the published list; `next` from the ledger, else from the list itself.
    public static func resolve(_ text: String, in snapshot: InboxDecisionSnapshot, next: Int?) -> Resolution {
        guard let number = number(text) else { return .unknown }
        if let entry = snapshot.entries.first(where: { $0.shortID == label(number) }) {
            return .open(entry)
        }
        var given = InboxShortNumbers(next: next ?? 1)
        given.keepAbove(snapshot)
        return number < given.next ? .closed : .unknown
    }

    /// The refusal a caller reads for a number that names no open entry: problem and way out.
    public static func refusal(_ text: String, _ resolution: Resolution) -> String? {
        let shown = number(text).map(label) ?? text
        switch resolution {
        case .open: return nil
        case .closed: return "SHORT_ID_CLOSED: \(shown) ist bereits geschlossen – nichts beantwortet."
        case .unknown: return "SHORT_ID_UNKNOWN: \(shown) unbekannt – Nummer aus cockpit_inbox_decisions nehmen."
        }
    }
}

/// A short number that names no open entry the caller may act on; the text says problem and way out.
public struct InboxShortIDRefusal: LocalizedError, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// The app's one writer of the ledger (`short-numbers.json` beside `decisions.json`): passes that overlap number
/// one after the other, and the file is written before the list that shows the numbers.
public actor InboxShortNumberLedger {
    private let desk: InboxDecisionDesk
    private var ledger: InboxShortNumbers?

    public init(desk: InboxDecisionDesk) {
        self.desk = desk
    }

    public func number(_ entries: [InboxDecisionEntry], now: Date) -> [InboxDecisionEntry] {
        let stored = ledger == nil ? desk.shortNumbers() : nil
        // An unreadable ledger is set aside, never overwritten; the new one starts above `short_id_next`.
        if ledger == nil, stored == nil, desk.hasShortNumberLedger, !desk.setAsideShortNumberLedger(now: now) {
            return entries
        }
        var current = ledger ?? stored ?? InboxShortNumbers()
        if ledger == nil {
            current.keepAbove(desk.snapshot())
        }
        let before = current
        let numbered = current.number(entries, now: now)
        if current != before || ledger == nil {
            // Unsaved, the numbers stay unpublished: the same pass next time gives them again from the same state.
            guard (try? desk.write(current, to: InboxDecisionDesk.shortNumbersName)) != nil else { return entries }
        }
        ledger = current
        return numbered
    }
}

public extension InboxDecisionDesk {
    internal static let shortNumbersName = "short-numbers.json"

    internal var hasShortNumberLedger: Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: Self.shortNumbersName).path)
    }

    /// Keeps an unreadable ledger as `short-numbers.unreadable-<time>.json` for inspection.
    internal func setAsideShortNumberLedger(now: Date) -> Bool {
        let file = directory.appending(path: Self.shortNumbersName)
        let aside = directory.appending(path: "short-numbers.unreadable-\(Int(now.timeIntervalSince1970)).json")
        return (try? FileManager.default.moveItem(at: file, to: aside)) != nil
    }

    /// The ledger the app wrote; nil before the first numbered list or when unreadable.
    func shortNumbers() -> InboxShortNumbers? {
        guard let data = try? Data(contentsOf: directory.appending(path: Self.shortNumbersName)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(InboxShortNumbers.self, from: data)
    }

    /// The open entry a short number names in the published list, or why none.
    func resolve(shortID: String) -> InboxShortNumbers.Resolution? {
        guard let snapshot = snapshot() else { return nil }
        return InboxShortNumbers.resolve(shortID, in: snapshot, next: shortNumbers()?.next)
    }
}
