import CoreDomain
import Foundation

/// TC#364: whether accepted work closes its ticket or is one part of it. A delegation is a part by default
/// (orchestrator decision of 11.12.2026); only a line that declares the ticket's own E2E step done makes it the
/// ticket's completion. Read from the worker's report, the lead handback's evidence and the lead's decision on the
/// reviewed commit; a lead's verdict on the ticket alone (TC#258) judges the whole ticket and counts as declared.
public enum BoardTicketCompletion {
    /// The line a report or a lead decision writes, as the partial-progress comment names it.
    public static let marker = "Ticket-Abschluss: ja"

    /// True when one line declares the ticket done: `Ticket-Abschluss: ja`, `completes_ticket: true` or
    /// `Ticket-E2E-Schritt belegt …`, case-insensitive, after an optional list bullet. A negated or other value
    /// ("nein", "nicht belegt", "Teil") never counts.
    public static func isDeclared(in texts: [String]) -> Bool {
        texts.flatMap { $0.split(whereSeparator: \.isNewline) }.contains { declares(String($0)) }
    }

    /// True when one line says the ticket is not done: `Ticket-Abschluss: nein|teil|no|false`. A lead's denial
    /// outweighs the worker's own declaration.
    public static func isDenied(in texts: [String]) -> Bool {
        texts.flatMap { $0.split(whereSeparator: \.isNewline) }.contains { line in
            let text = normalized(String(line))
            return ["ticket-abschluss:", "completes_ticket:", "completes-ticket:"].contains { key in
                guard text.hasPrefix(key) else { return false }
                let value = text.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
                return ["nein", "no", "false", "teil"].contains { value.hasPrefix($0) }
            }
        }
    }

    /// TC#376: the structured `completes_ticket` before any free text. The lead's field (given on exactly the
    /// judged commit) decides first; the worker's counts only when `reportCommitMatches` (the commit the receipt
    /// noted for that report is the judged one). Nil: neither field applies, the free-text lines decide.
    public static func structured(lead: Bool?, report: Bool?, reportCommitMatches: Bool) -> Bool? {
        if let lead {
            return lead
        }
        return report == true && reportCommitMatches ? true : nil
    }

    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "-*•>"))).lowercased()
    }

    static func declares(_ raw: String) -> Bool {
        let line = normalized(raw)
        for key in ["ticket-abschluss:", "completes_ticket:", "completes-ticket:"] where line.hasPrefix(key) {
            let value = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            return ["ja", "yes", "true"].contains {
                value == $0 || value.hasPrefix($0 + " ") || value.hasPrefix($0 + ",")
            }
        }
        guard line.hasPrefix("ticket-e2e-schritt belegt") else { return false }
        return !line.contains("nicht") && !line.contains("offen")
    }

    /// The comment a proven part leaves instead of a column move; names only the candidate (privacy rule).
    public static func progressComment(candidate: String?) -> String {
        "Teil erledigt\(candidate.map { " (Kandidat \($0))" } ?? ""): Abnahme und Integration belegt, "
            + "ohne Abschlusserklärung bleibt das Ticket in seiner Spalte. Den Abschluss erklärt erst ein Bericht "
            + "oder eine Lead-Entscheidung mit der Zeile „\(marker)“ und belegtem Ticket-E2E-Schritt."
    }

    /// What the board slot does with an item in "In Arbeit"/"Abnahme" whose current candidate is E2E-proven and
    /// merged.
    public enum Step: Equatable, Sendable {
        /// Declared completion on a candidate no hand reset took back: `markImplemented`.
        case implement
        /// A part: one progress comment per candidate, no column move.
        case noteProgress
        /// Nothing: the comment was written already, or a hand reset holds this candidate.
        case hold
    }

    public static func step(
        for item: BoardItem, evidence: BoardEvidence, ledger: BoardImplementedLedger,
    ) -> Step {
        let candidate = evidence.currentCandidate ?? ""
        if ledger.isHeld(item.reference, candidate: candidate) {
            return .hold
        }
        if evidence.completesTicket {
            return .implement
        }
        return ledger.hasNotedProgress(item.reference, candidate: candidate) ? .hold : .noteProgress
    }

    /// Proven and merged on the current candidate, in a column the slot would otherwise carry forward.
    public static func isProvenPart(_ item: BoardItem, evidence: BoardEvidence) -> Bool {
        [.inArbeit, .abnahme].contains(item.column)
            && evidence.hasE2EForCurrentCandidate && evidence.mergedToRemoteDefault
    }
}
