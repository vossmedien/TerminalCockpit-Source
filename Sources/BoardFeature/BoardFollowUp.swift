import CoreDomain
import Foundation

/// When a follow-up step may start (TC#344): after another ticket is accepted, or once an address answers
/// publicly ("Link setzen, sobald die Domain öffentlich ist"). A condition the Cockpit cannot check is `manual`:
/// the ticket still exists, its lead starts it. A step that is a prerequisite of another ticket (TC#392) waits on
/// nothing: it starts at once and the other ticket carries the dependency, never the reverse cycle.
public enum BoardFollowUpCondition: Codable, Equatable, Sendable {
    case ticketDone(BoardIssueReference)
    case prerequisite(of: BoardIssueReference)
    case reachable(URL)
    case manual(String)

    public var text: String {
        switch self {
        case let .ticketDone(reference): "nach Abnahme von \(reference.text)"
        case let .prerequisite(reference): "keine – Voraussetzung für \(reference.text), das darauf wartet"
        case let .reachable(url): "sobald \(url.absoluteString) öffentlich erreichbar ist"
        case let .manual(words): words
        }
    }

    /// Whether the Cockpit checks and fires it by itself.
    public var isAutomatic: Bool {
        if case .manual = self {
            return false
        }
        return true
    }
}

/// One follow-up step a worker's report names, from its creation as a board ticket to its start.
public struct BoardFollowUp: Codable, Equatable, Sendable {
    /// Delegation plus the step's words: the same report taken again adds nothing.
    public var key: String
    public var delegationID: String
    public var projectID: String
    public var title: String
    public var condition: BoardFollowUpCondition
    /// Files the step may change: the line's own, else the reporting delegation's.
    public var ownedFiles: [String]
    /// The files the line itself names (`Dateien:`), for the duplicate check (TC#414); nil in older entries.
    public var namedFiles: [String]?
    public var createdAt: Date
    /// The ticket made for it; nil until the board pass created it.
    public var reference: BoardIssueReference?
    /// When its condition held and the ticket went to „Bereit“.
    public var firedAt: Date?
    /// The last start the pass tried, and whether it took.
    public var startTriedAt: Date?
    public var startedAt: Date?
    /// The last time a reachability condition was probed.
    public var probedAt: Date?

    public init(
        delegationID: String, projectID: String, title: String, condition: BoardFollowUpCondition,
        ownedFiles: [String], createdAt: Date, namedFiles: [String]? = nil,
    ) {
        key = delegationID + "|" + title.lowercased()
        self.delegationID = delegationID
        self.projectID = projectID
        self.title = title
        self.condition = condition
        self.ownedFiles = ownedFiles
        self.namedFiles = namedFiles
        self.createdAt = createdAt
    }
}

/// TC#344, gap 1: a follow-up step never lives only in a report's prose. A report line
/// `Folgeschritt: <was> | wenn: <Bedingung> [| Dateien: `a`, `b`]` becomes a board ticket in „Briefing“ with a
/// complete briefing and the label `grund:bedingung`; once its condition holds the Cockpit moves it to „Bereit“
/// and starts it over the start button's own path, without a lead turn. Pure: the caller reads reports, the
/// board and the network.
public enum BoardFollowUps {
    public static let linePrefix = "folgeschritt:"
    public static let conditionLabel = BoardLabel.blockReasonPrefix + BoardLabel.waitingForCondition
    /// A reachability condition is probed at most this often; a refused start is tried again after this.
    public static let probeInterval: TimeInterval = 10 * 60
    public static let startRetry: TimeInterval = 15 * 60
    /// Ceiling of follow-ups one report may create (a runaway list stays a report, not a board flood).
    public static let perReport = 5
    /// A condition still open, or a fired ticket never started, after this goes back to the lead.
    public static let maxWait: TimeInterval = 7 * 24 * 60 * 60
    /// Words that make a `#12` in a condition the ticket to wait for; a bare reference counts as well.
    static let ticketWords = ["nach", "abnahme", "abgenommen", "erledigt", "umgesetzt", "geschlossen"]
    /// A ticket right after a prerequisite word is the one waiting on the step (TC#392: „vor #12“, „Voraussetzung
    /// für #12“, „blockiert #12“, „bevor #12 abgenommen ist“). Only these switch; with „nach“ in the words it
    /// stays an ordinary follow-up, and so does a negated or „erst“ phrasing („nicht vor #12“ means wait), so a
    /// misread never drops a real one.
    static let prerequisitePattern = #"\b(?:vor|bevor|voraussetzung\w*(?: für| von)|blockiert|blockt)\s+"#
        + #"(?:abnahme(?: von)?\s+)?"# + referencePattern
    static let referencePattern = #"(?:([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+))?#(\d+)"#
    /// One follow-up step as a report line names it.
    public typealias Step = (title: String, condition: BoardFollowUpCondition, files: [String])

    /// The follow-up steps a report names (summary and next step), in order, at most `perReport`. A bare `#12`
    /// refers to `repository`.
    public static func parse(_ texts: [String], repository: String?) -> [Step] {
        var seen = Set<String>()
        var result: [Step] = []
        for line in texts.flatMap({ $0.components(separatedBy: .newlines) }) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            trimmed = String(trimmed.drop { "-*•".contains($0) }).trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix(linePrefix) else { continue }
            let segments = trimmed.dropFirst(linePrefix.count).split(separator: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let title = segments.first, !title.isEmpty, seen.insert(title.lowercased()).inserted else { continue }
            let when = segments.dropFirst().compactMap { value(of: $0, keys: ["wenn:", "bedingung:", "auslöser:"]) }
            let files = segments.dropFirst().compactMap { value(of: $0, keys: ["dateien:", "umfang:"]) }
                .flatMap(BoardFollowUps.files)
            result.append((title, condition(when.first ?? "", repository: repository), files))
            if result.count == perReport {
                break
            }
        }
        return result
    }

    public static func condition(_ words: String, repository: String?) -> BoardFollowUpCondition {
        let text = words.trimmingCharacters(in: .whitespaces)
        if let url = firstURL(in: text) {
            return .reachable(url)
        }
        if !BoardFollowUpTriage.matches(#"\b(?:nach|nicht|kein\w*|erst|frühestens|ohne)\b"#, text),
           let waiting = reference(prerequisitePattern, in: text, repository: repository) {
            return .prerequisite(of: waiting)
        }
        if let reference = firstReference(in: text, repository: repository) {
            return .ticketDone(reference)
        }
        return .manual(text.isEmpty ? "ohne Bedingung im Bericht" : text)
    }

    /// The issue title and briefing body; every required section is filled (`BoardBriefing.requiredSections`),
    /// so the start's briefing check passes once the condition holds.
    public static func issue(_ followUp: BoardFollowUp) -> (title: String, body: String) {
        // An address condition names a public state: the start's contract then asks for the live end state.
        let observed = if case let .reachable(url) = followUp.condition {
            " Adresse: \(url.absoluteString)"
        } else {
            ""
        }
        let files = followUp.ownedFiles.isEmpty
            ? "Keine Dateien im Bericht genannt: der Projektlead ergänzt sie vor dem Start."
            : followUp.ownedFiles.map { "`\($0)`" }.joined(separator: ", ")
        let body = """
        ## Nutzerwortlaut
        > Folgeschritt aus Auftrag \(followUp.delegationID): \(followUp.title)

        ## Ergebnis
        \(followUp.title)

        ## Auslösebedingung
        \(followUp.condition.text)

        ## E2E-Schritt
        Nach dem Start: Ergebnis aus „Ergebnis“ am beobachteten Endzustand belegt.\(observed)

        ## Reproduktion vorher
        Der Bericht von Auftrag \(followUp.delegationID) nannte diesen Schritt; seine Bedingung war offen.

        ## Umfang
        \(files)

        ## Abhängigkeiten
        \(followUp.condition.text)

        ## Entscheidungen
        Keine offenen.

        ## Risiko und Prüfung
        Das Cockpit startet das Ticket selbst, sobald die Bedingung erfüllt ist; Abnahme am beobachteten Endzustand.
        """
        return ("Folgeschritt: " + followUp.title, body)
    }

    /// The comment on the ticket a prerequisite step was made for (TC#392).
    public static func dependencyComment(_ followUp: BoardFollowUp, step: BoardIssueReference) -> String {
        "Abhängigkeit: \(step.text) ist Voraussetzung für dieses Ticket "
            + "(Folgeschritt aus Auftrag \(followUp.delegationID): „\(followUp.title)“)."
    }

    /// Whether the condition holds: a referenced ticket is accepted (column or label), an address answered.
    /// `reachable` is nil when it was not probed (yet).
    public static func isMet(
        _ condition: BoardFollowUpCondition, items: [BoardItem], reachable: Bool?,
    ) -> Bool {
        switch condition {
        case let .ticketDone(reference):
            guard let item = items.first(where: { BoardLeadReservations.same($0.reference, reference) }) else {
                return false
            }
            return item.column.isDone || item.column == .umgesetzt || item.isDelivered
        case .prerequisite:
            return true
        case .reachable:
            return reachable == true
        case .manual:
            return false
        }
    }

    /// Whether the ticket carries the waiting label (any spelling GitHub keeps).
    public static func waitsForCondition(_ item: BoardItem) -> Bool {
        item.labels.contains { BoardItem.blockReasonLabel($0) == BoardLabel.waitingForCondition }
    }

    /// The ticket's step after its condition held: „Bereit“ without the waiting label; nil when it is no longer
    /// waiting on the board (moved by someone, bound, closed) – then the Cockpit leaves it alone.
    public static func fired(_ item: BoardItem) -> BoardItem? {
        guard item.binding == nil, !item.column.isDone, waitsForCondition(item),
              [.eingang, .zugeordnet, .briefing, .bereit].contains(item.column) else { return nil }
        var next = item
        next.labels = next.labels.filter { BoardItem.blockReasonLabel($0) != BoardLabel.waitingForCondition }
        next.column = .bereit
        return next
    }

    /// The ticket handed back to its lead after `maxWait`: the waiting label off, column unchanged; nil when it
    /// no longer carries it.
    public static func released(_ item: BoardItem) -> BoardItem? {
        guard waitsForCondition(item) else { return nil }
        var next = item
        next.labels = next.labels.filter { BoardItem.blockReasonLabel($0) != BoardLabel.waitingForCondition }
        return next
    }

    /// The ticket as created: „Briefing“ with the waiting label (an automatic condition only), so neither the
    /// intake pass nor the overdue escalation takes it while it waits.
    public static func parked(_ item: BoardItem, condition: BoardFollowUpCondition) -> BoardItem? {
        guard item.column == .eingang else { return nil }
        var next = item
        next.column = .briefing
        if condition.isAutomatic {
            next.labels.insert(conditionLabel)
        }
        return next
    }

    /// Whether a fired ticket's start is due now: not started, never tried or last tried `startRetry` ago.
    public static func startDue(_ followUp: BoardFollowUp, now: Date) -> Bool {
        guard followUp.firedAt != nil, followUp.startedAt == nil else { return false }
        return followUp.startTriedAt.map { now.timeIntervalSince($0) >= startRetry } ?? true
    }

    /// Whether a reachability probe is due now.
    public static func probeDue(_ followUp: BoardFollowUp, now: Date) -> Bool {
        guard case .reachable = followUp.condition, followUp.reference != nil, followUp.firedAt == nil
        else { return false }
        return followUp.probedAt.map { now.timeIntervalSince($0) >= probeInterval } ?? true
    }

    private static func value(of segment: String, keys: [String]) -> String? {
        let lower = segment.lowercased()
        guard let key = keys.first(where: { lower.hasPrefix($0) }) else { return nil }
        return segment.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
    }

    private static func files(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "`'\" ")) }
            .filter { !$0.isEmpty && $0 != "/" && $0 != "." && !$0.hasPrefix("..") }
    }

    private static func firstURL(in text: String) -> URL? {
        let token = text.split(whereSeparator: \.isWhitespace).map(String.init).first {
            $0.lowercased().hasPrefix("https://") || $0.lowercased().hasPrefix("http://")
        }
        guard let token else { return nil }
        let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"()<>.,;"))
        // Only a public https name: never plain http, localhost, an IP literal or a single-label host.
        guard let url = URL(string: cleaned), url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host.contains("."), host != "localhost", !host.hasSuffix(".local"),
              host.contains(where: \.isLetter), !host.contains(":") else { return nil }
        return url
    }

    private static func firstReference(in text: String, repository: String?) -> BoardIssueReference? {
        let lower = text.lowercased()
        let bare = !text.contains(where: \.isWhitespace)
        guard bare || ticketWords.contains(where: lower.contains) else { return nil }
        return reference(referencePattern, in: text, repository: repository)
    }

    /// The first match of `pattern`, whose last two groups are the optional `owner/repo` and the number.
    private static func reference(_ pattern: String, in text: String, repository: String?) -> BoardIssueReference? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numberRange = Range(match.range(at: 2), in: text), let number = Int(text[numberRange]), number > 0
        else { return nil }
        let named = Range(match.range(at: 1), in: text).map { String(text[$0]) }
        guard let owner = named ?? repository else { return nil }
        return BoardIssueReference(repository: owner, number: number)
    }
}
