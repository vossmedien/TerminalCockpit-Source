import BoardFeature
import CoreDomain
import Foundation

/// TC#358: the proofs `cockpit_board_set` reads before it moves a ticket a lead cannot otherwise reach.
/// - „Abgenommen“: the existing acceptance proof only, a closed issue whose last journey verdict is
///   „## Journey-Abnahme: bestanden“ (no new proof type).
/// - „Umgesetzt“ → „Bereit“: a failed journey („Journey-Abnahme: durchgefallen“, „nicht bestanden“ or
///   „fehlgeschlagen“, also as „Journey-Ergebnis: …“) after the latest move to „Umgesetzt“ the comments record.
/// - „Bereit“: the housekeeping return's gate (`BoardBriefingReturn.gaps`), so whatever a lead sets there the
///   next pass does not send back to „Briefing“: no status ping-pong.
extension CockpitBoardStatusRequests {
    enum JourneyVerdict: Equatable { case passed, failed }

    /// How the Cockpit's comments record a move to „Umgesetzt“ (`BoardDeliveredStage`).
    static let implementedMarker = "→ „\(BoardColumn.umgesetzt.rawValue)“"

    /// The last journey verdict after the latest recorded move to „Umgesetzt“ or rework back to „Bereit“ (a lead's
    /// own „Umgesetzt“ writes no comment, so the rework comment ends the old verdict's round); nil when none.
    static func journeyVerdict(in comments: [String]) -> JourneyVerdict? {
        var verdict: JourneyVerdict?
        for comment in comments {
            if comment.contains(implementedMarker) || comment.hasPrefix(reworkMarker) {
                verdict = nil
            }
            for line in comment.split(whereSeparator: \.isNewline) {
                verdict = Self.verdict(of: line) ?? verdict
            }
        }
        return verdict
    }

    /// A passed verdict only as the acceptance heading; a failed one as heading or plain line.
    private static func verdict(of line: Substring) -> JourneyVerdict? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let heading = trimmed.hasPrefix("#")
        let text = trimmed.drop { $0 == "#" || $0 == " " || $0 == "*" }.lowercased()
        let keys = ["journey-abnahme:", "journey-ergebnis:"]
        guard let key = keys.first(where: { text.hasPrefix($0) }) else { return nil }
        let value = text.dropFirst(key.count).drop { $0 == " " || $0 == "*" }
        if ["durchgefallen", "nicht bestanden", "fehlgeschlagen"].contains(where: { value.hasPrefix($0) }) {
            return .failed
        }
        guard heading, key == keys[0], value.hasPrefix("bestanden") else { return nil }
        return .passed
    }

    static func acceptedRefusal(_ item: BoardItem, comments: [String]) -> String? {
        guard item.isClosed else {
            return "„\(BoardColumn.abgenommen.rawValue)“ nur für ein geschlossenes Issue; "
                + "erst nach der Abnahme schließen."
        }
        guard journeyVerdict(in: comments) == .passed else {
            return "„\(BoardColumn.abgenommen.rawValue)“ braucht als letztes Journey-Urteil einen Kommentar "
                + "„## Journey-Abnahme: bestanden“."
        }
        return nil
    }

    static func failedJourneyRefusal(comments: [String]) -> String? {
        guard journeyVerdict(in: comments) != .failed else { return nil }
        return heldText(.umgesetzt) + " Zurück nach „\(BoardColumn.bereit.rawValue)“ nur nach durchgefallener "
            + "Journey: Kommentar „## Journey-Abnahme: durchgefallen“ mit Beleg nach dem Schritt nach "
            + "„\(BoardColumn.umgesetzt.rawValue)“."
    }

    /// The gate's gaps as the refusal of „Bereit“; nil when the start would pass it.
    static func readyRefusal(body: String) -> String? {
        let gaps = BoardBriefingReturn.gaps(in: body)
        let sections = gaps.filter { $0 != BoardBriefingReturn.scopeGap }
        var parts = BoardBriefing.refusal(missing: sections).map { [$0] } ?? []
        if gaps.contains(BoardBriefingReturn.scopeGap) {
            parts.append("Nicht „\(BoardColumn.bereit.rawValue)“: „\(BoardBriefingReturn.scopeGap)“ nennt keine "
                + "Datei und keinen Ordner; ohne Dateiliste lehnt der Start ab und das Ticket ginge zurück auf "
                + "„\(BoardColumn.briefing.rawValue)“. Datei-Allowlist als „### Umfang (Datei-Allowlist)“ anhängen.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The ticket a failed journey sends back: open, without the old binding and without label `umgesetzt`, so
    /// neither the label alignment (`BoardDeliveredStage`) nor the closed-issue pass moves it again.
    static func reworked(_ item: BoardItem) -> BoardItem {
        var next = item
        next.column = .bereit
        next.binding = nil
        next.labels = item.labels.filter { !BoardLabel.isDelivered($0) }
        next.isClosed = false
        return next
    }

    static let reworkMarker = "Journey durchgefallen: Status „\(BoardColumn.umgesetzt.rawValue)“ zurück nach "
        + "„\(BoardColumn.bereit.rawValue)“"
    static let reworkComment = reworkMarker + " (Lead per cockpit_board_set); Bindung und Label "
        + "`\(BoardLabel.delivered)` entfernt, das Ticket startet wie jedes „\(BoardColumn.bereit.rawValue)“-Ticket."
}
