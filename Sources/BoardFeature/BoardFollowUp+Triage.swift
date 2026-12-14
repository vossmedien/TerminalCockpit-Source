import CoreDomain
import Foundation

/// TC#414: whether a follow-up step is new work at all, before its ticket is created. A step that is a lead
/// decision, board status upkeep or a step waiting on an open ticket goes to the lead as a note; a step an open
/// ticket of the same repository already covers (ticket reference, files or folders, tests, command) becomes a
/// comment on that ticket. Only the rest becomes a new issue – otherwise every report spawns a ticket whose
/// briefing spawns the next one. Pure: the caller reads the board and the issue texts.
public enum BoardFollowUpTriage {
    public enum Reason: Equatable, Sendable {
        case leadDecision
        case statusUpkeep
        /// A conditional step (`wenn: #N`) on a ticket that is still open.
        case waitsOnOpenTicket(BoardIssueReference)
        /// The step's subject is the ticket it waits on (`#387 umsetzen | wenn: nach Abnahme #387`): that ticket's
        /// own work, already delivered or done, never a new ticket (TC#412).
        case ownTicket(BoardIssueReference)
    }

    public enum Outcome: Equatable, Sendable {
        case create
        case leadNote(Reason)
        /// An open ticket covers the step; the words say what matched.
        case comment(BoardIssueReference, String)
    }

    /// Whole words that make the step the lead's decision or acceptance, not a worker's task.
    static let leadPattern = #"\b(lead entscheidet|entscheidet der lead|lead-entscheidung|entscheidung des leads|"#
        + #"nimmt( \S+)? ab|abnehmen|abnimmt)\b"#
    /// A board column after „auf“ (`auf Bereit setzen`), whole words only (never „auf Bereitschaft“).
    static let columnPattern = #"\bauf (eingang|zugeordnet|briefing|bereit|in arbeit|abnahme|bitte prüfen|"#
        + #"umgesetzt|abgenommen|erledigt|wartet auf dich)\b"#
    /// Verbs of a board move, whole words only (never „erstellen“, „darstellen“).
    static let movePattern = #"\b(setzen|stellen|schieben|ziehen|verschieben|zurücksetzen|entfernen)\b"#
    /// Test words too generic to name one test (`UI-Tests`, `Tests`).
    static let genericTestPrefixes: Set<String> = ["", "ui", "unit", "e2e", "smoke", "alle", "die", "integration"]
    /// How long unreadable candidate texts hold a step back from creation (a ticket that stays unreadable must
    /// not block new work for `BoardFollowUps.maxWait`).
    public static let unreadableWait: TimeInterval = 60 * 60
    /// At most this many open tickets have their text read for one step.
    public static let bodyLimit = 40

    /// What happens to a step not yet created. `open` are the board's items; only open tickets of `repository`
    /// count. `bodies` holds the issue texts read for this step (missing ones match by title only).
    public static func decide(
        _ followUp: BoardFollowUp, repository: String, items: [BoardItem], bodies: [BoardIssueReference: String],
    ) -> Outcome {
        let title = followUp.title.lowercased()
        if matches(leadPattern, title) {
            return .leadNote(.leadDecision)
        }
        if isStatusUpkeep(title) {
            return .leadNote(.statusUpkeep)
        }
        // The ticket the reporting delegation works on is its origin, never a duplicate of its next step.
        let open = openTickets(repository: repository, items: items)
        let others = open.filter { $0.binding?.delegationID != followUp.delegationID }
        if let match = covering(followUp, open: others, bodies: bodies) {
            return .comment(match.reference, match.words)
        }
        if case let .ticketDone(reference) = followUp.condition,
           let waited = open.first(where: { BoardLeadReservations.same($0.reference, reference) }) {
            return .leadNote(.waitsOnOpenTicket(waited.reference))
        }
        if let waited = waitedReference(followUp), waited.repository.lowercased() == repository.lowercased(),
           references(in: title).first == waited.number, matches(#"^((ticket|issue) )?#\d+\b"#, title) {
            return .leadNote(.ownTicket(waited))
        }
        return .create
    }

    /// Whether matching needs issue texts: the step names a file, folder, test or command.
    public static func needsBodies(_ followUp: BoardFollowUp) -> Bool {
        let signature = signature(of: followUp)
        return !signature.paths.isEmpty || !signature.tests.isEmpty || !signature.commands.isEmpty
    }

    /// Open tickets of the repository whose text to read, the waited-on ticket first, then newest first (a
    /// ticket an earlier pass created for the same work is among the newest).
    public static func bodyCandidates(
        _ followUp: BoardFollowUp, repository: String, items: [BoardItem],
    ) -> [BoardIssueReference] {
        let open = openTickets(repository: repository, items: items)
            .filter { $0.binding?.delegationID != followUp.delegationID }.map(\.reference).reversed()
        let first = waitedReference(followUp).flatMap { ref in open.first { BoardLeadReservations.same($0, ref) } }
        let rest = open.filter { ref in first.map { !BoardLeadReservations.same($0, ref) } ?? true }
        return Array(([first].compactMap(\.self) + rest).prefix(bodyLimit))
    }

    /// The note to the project lead for a step that became no ticket; `commented` is false when the comment on
    /// the covering ticket kept failing until `BoardFollowUps.maxWait` (the step still becomes no ticket).
    public static func leadNote(_ followUp: BoardFollowUp, outcome: Outcome, commented: Bool = true) -> String {
        let head = "Folgeschritt aus Auftrag \(followUp.delegationID) nicht als Ticket angelegt: „\(followUp.title)“."
        let reason = switch outcome {
        case .create: ""
        case .leadNote(.leadDecision): "Lead-Entscheidung bzw. Abnahme – bitte selbst entscheiden."
        case .leadNote(.statusUpkeep): "Board-Statuspflege – bitte selbst setzen (board-ticket/cockpit_board_set)."
        case let .leadNote(.waitsOnOpenTicket(reference)):
            "wartet auf das offene \(reference.text) – nach dessen Abnahme selbst anstoßen."
        case let .leadNote(.ownTicket(reference)):
            "ist die Arbeit von \(reference.text) selbst, auf das er wartet – dort fortsetzen, kein neues Ticket."
        case let .comment(reference, words):
            "\(reference.text) deckt ihn ab (\(words)); "
                + (commented ? "als Kommentar dort angehängt." : "Kommentar dort gescheitert.")
        }
        return reason.isEmpty ? head : head + " Grund: " + reason
    }

    /// The comment on the ticket that already covers the step.
    public static func comment(_ followUp: BoardFollowUp, words: String) -> String {
        """
        Folgeschritt aus Auftrag \(followUp.delegationID) als Hinweis statt neuem Ticket (gleicher Bezug: \(words)):
        > \(followUp.title)
        """
    }

    // MARK: - Rules

    /// A column move (`auf Bereit setzen`), or a status, label or close step on a named ticket (`#12`). Whole
    /// words, so „Board-Status-Anzeige korrigieren“, „Ticket-Dialog schließen“ or „Lücke schließen“ stay work.
    static func isStatusUpkeep(_ title: String) -> Bool {
        let moves = matches(movePattern, title)
        if moves, matches(columnPattern, title) {
            return true
        }
        guard !references(in: title).isEmpty else { return false }
        if moves, matches(#"\b(status|label)\b"#, title) {
            return true
        }
        // The ticket is the object („#12 schließen“, „schließe Issue #12“), never context („Lücke aus #12 schließen“).
        return matches(#"^((ticket|issue) )?#\d+\b.*\bschlie(ß|ss)en\b"#, title)
            || matches(#"\bschlie(ß|ss)(en|e) ((das )?(ticket|issue) )?#\d+"#, title)
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func openTickets(repository: String, items: [BoardItem]) -> [BoardItem] {
        items.filter {
            $0.reference.repository.lowercased() == repository.lowercased() && !$0.isClosed && !$0.column.isDone
                && $0.column != .umgesetzt && !$0.isDelivered
        }.sorted { $0.reference.number < $1.reference.number }
    }

    static func waitedReference(_ followUp: BoardFollowUp) -> BoardIssueReference? {
        if case let .ticketDone(reference) = followUp.condition {
            return reference
        }
        return nil
    }

    /// The first open ticket that covers the step: a `#N` the title names, else a file, folder, test or command
    /// its title or text names. The waited-on ticket is checked first.
    static func covering(
        _ followUp: BoardFollowUp, open: [BoardItem], bodies: [BoardIssueReference: String],
    ) -> (reference: BoardIssueReference, words: String)? {
        for number in references(in: followUp.title) {
            if let item = open.first(where: { $0.reference.number == number }) {
                return (item.reference, "Ticketbezug \(item.reference.text)")
            }
        }
        let signature = signature(of: followUp)
        let waited = waitedReference(followUp)
        let ordered = open.filter { item in waited.map { BoardLeadReservations.same(item.reference, $0) } ?? false }
            + open.filter { item in waited.map { !BoardLeadReservations.same(item.reference, $0) } ?? true }
        for item in ordered {
            let text = (item.title + "\n" + (bodies[item.reference] ?? "")).lowercased()
            let words = Set(tokens(text))
            if let path = signature.paths.first(where: { covers(words, path: $0) }) {
                return (item.reference, "Datei/Ordner `\(path)`")
            }
            if let test = signature.tests.first(where: words.contains) {
                return (item.reference, "Test `\(test)`")
            }
            if let command = signature.commands.first(where: { normalized(text).contains($0) }) {
                return (item.reference, "Befehl `\(command)`")
            }
        }
        return nil
    }

    /// The ticket names the path itself, a folder holding it or a file inside it (whole tokens, never a part of
    /// a longer name); a folder counts from three levels deep (`docs/qa/journey/`), never `Sources/` or `docs/qa/`.
    static func covers(_ words: Set<String>, path: String) -> Bool {
        let step = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return words.filter(isPath).contains { token in
            let named = token.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if named == step {
                return true
            }
            let (outer, inner) = named.count < step.count ? (named, step) : (step, named)
            return outer.split(separator: "/").count >= 3 && inner.hasPrefix(outer + "/")
        }
    }

    struct Signature: Equatable {
        var paths: [String] = []
        var tests: [String] = []
        var commands: [String] = []
    }

    /// Files and folders (the line's `Dateien:` and paths in its title), test names and backticked commands.
    static func signature(of followUp: BoardFollowUp) -> Signature {
        var result = Signature()
        let title = followUp.title
        let tokens = tokens(title)
        let named = (followUp.namedFiles ?? []).map { $0.lowercased() }.filter(isPath)
        result.paths = unique(named + tokens.filter(isPath).map { $0.lowercased() })
        result.tests = unique(tokens.filter(isTest).map { $0.lowercased() })
        result.commands = unique(backticked(title).filter { $0.contains(" ") }.map(normalized))
        return result
    }

    static func tokens(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map {
            var token = $0.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"„“”‚‘()<>[],;:!?*"))
            while token.hasSuffix(".") {
                token.removeLast()
            }
            return token
        }
    }

    /// A relative path with a folder (`a/b.swift`, `docs/qa/x/`); a bare file name is too common to match on.
    static func isPath(_ token: String) -> Bool {
        let parts = token.split(separator: "/")
        return parts.count >= 2 && !token.contains("://") && !token.hasPrefix("/")
            && parts.allSatisfy { $0 != ".." && $0.contains(where: { $0.isLetter || $0.isNumber }) }
    }

    static func isTest(_ token: String) -> Bool {
        let lower = token.lowercased()
        guard let suffix = ["tests", "test"].first(where: lower.hasSuffix) else { return false }
        let prefix = lower.dropLast(suffix.count).replacingOccurrences(of: "-", with: "")
        return !genericTestPrefixes.contains(prefix) && (prefix.count >= 3 || prefix.contains(where: \.isNumber))
    }

    static func references(in text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w/])#(\d+)\b"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).flatMap { Int(text[$0]) }
        }
    }

    static func backticked(_ text: String) -> [String] {
        let parts = text.components(separatedBy: "`")
        return stride(from: 1, to: parts.count - 1, by: 2).map { parts[$0] }.filter { !$0.isEmpty }
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
