import CoreDomain
import Foundation

/// TC#358: a "Bereit" ticket the delegation's briefing gate refuses (a required section missing or empty, or a
/// "## Umfang" without a file, `BoardBriefing.refusal(missing:files:on:board:)`) goes back to "Briefing" with
/// the gaps on the ticket, and its lead is told; it never lies in "Bereit" waiting for a start that cannot take
/// (TC#339 lay there 25 h). Only the gate's existing rules, no new one. A ticket with a waiting reason
/// (`grund:<wert>`) or a binding is left alone. The Cockpit only ever moves it back: "Bereit" again is the lead's
/// step after the supplement, so there is no status ping-pong.
public enum BoardBriefingReturn {
    /// The gap a scope without any file is named by, beside the missing sections.
    public static let scopeGap = "Umfang (Datei-Allowlist)"

    /// The ticket the check looks at: open, in "Bereit", unbound and without a waiting reason.
    public static func checks(_ item: BoardItem) -> Bool {
        item.column == .bereit && item.binding == nil && item.blockReason == nil && !item.isClosed
    }

    /// What the gate misses, in template order, the scope without a file last; empty when a start passes it.
    public static func gaps(in body: String?) -> [String] {
        let missing = BoardBriefing.missingSections(in: body)
        let scoped = missing.contains("Umfang")
            || BoardBriefing.contract(ownedFiles: BoardBriefing.ownedFiles(in: body)) != nil
        return scoped ? missing : missing + [scopeGap]
    }

    public static func comment(gaps: [String]) -> String {
        "Zurück auf „\(BoardColumn.briefing.rawValue)“: Das Briefing-Gate der Delegation lehnt den Start ab. "
            + "Fehlt oder ist leer: " + named(gaps) + ". Ergänzung anhängen, dann "
            + "cockpit_board_set status=\(BoardColumn.bereit.rawValue); danach startet das Ticket wie jedes "
            + "„\(BoardColumn.bereit.rawValue)“-Ticket."
    }

    public static func leadText(_ returned: [(reference: BoardIssueReference, gaps: [String])]) -> String {
        "Board: \(returned.count) Ticket(s) von „\(BoardColumn.bereit.rawValue)“ zurück auf "
            + "„\(BoardColumn.briefing.rawValue)“, weil das Briefing-Gate den Start ablehnt. Bitte das Briefing "
            + "ergänzen (anhängen) und dann mit cockpit_board_set auf „\(BoardColumn.bereit.rawValue)“ setzen:\n"
            + returned.map { "- \($0.reference.text): fehlt " + named($0.gaps) }.joined(separator: "\n")
    }

    private static func named(_ gaps: [String]) -> String {
        gaps.map { "„\($0)“" }.joined(separator: ", ")
    }
}

public extension BoardWorkflow {
    /// TC#358: moves a ticket the gate refuses from "Bereit" back to "Briefing" and comments the gaps. Nil when
    /// the board holds something else meanwhile (bound, another column, a waiting reason, closed): nothing
    /// written. The move stands when the comment fails; the caller still tells the lead.
    @discardableResult
    func returnToBriefing(_ reference: BoardIssueReference, gaps: [String]) async throws -> BoardItem? {
        var moved = false
        let written = try await update(reference) { current in
            moved = BoardBriefingReturn.checks(current)
            guard moved else { return nil }
            var briefing = current
            briefing.column = .briefing
            return briefing
        }
        guard moved else { return nil }
        try? await board.comment(on: reference, text: BoardBriefingReturn.comment(gaps: gaps))
        return written
    }
}
