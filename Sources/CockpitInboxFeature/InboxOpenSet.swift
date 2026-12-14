import Foundation

/// The one set of open entries every surface shows (TC#179): the Mac inbox's decisions (questions, stalls,
/// failed or waiting results) and the board's tickets that wait for the user ("Wartet auf dich",
/// "Bitte prüfen"). `decisions.json` holds it; the web dashboard lists its questions as question rows and
/// takes the rest from `notices`, so both count the same entries under the same rules.
public enum InboxOpenSet {
    /// Kind of a board ticket that waits for the user; its event ID is the mirrored question ID.
    public static let boardKind = "board"

    /// The decisions, then each board ticket the decisions do not already name.
    public static func entries(decisions: [InboxDecisionEntry], board: [InboxDecisionEntry]) -> [InboxDecisionEntry] {
        var seen = Set(decisions.map(\.eventID))
        return decisions + board.filter { seen.insert($0.eventID).inserted }
    }

    /// What rings for the user now: neither put off on the Mac (`snoozed_until`) nor held by YOLO for its
    /// owner's grace (W10). The same rule the question list applies (`suppressesAttention`).
    public static func visible(_ entries: [InboxDecisionEntry], now: Date) -> [InboxDecisionEntry] {
        entries.filter { entry in
            entry.yoloHeld != true && !(entry.snoozedUntil.map { $0 > now } ?? false)
        }
    }

    /// Kind of a question, from the inbox or a tile dialog; a surface lists those as its question rows.
    public static let questionKind = "question"

    /// True for an expired note delivery failure (`NOTE_DELIVERY_EXPIRED`) that can never be rescued.
    public static func isExpiredNotice(_ entry: InboxDecisionEntry) -> Bool {
        entry.eventID.hasPrefix("external-note-failed|") && entry.body.contains("NOTE_DELIVERY_EXPIRED")
    }

    /// Live open decisions for "Wartet auf dich" (TC#320): excludes GitHub board cards (tracked
    /// separately under `/tickets` / "Bitte prüfen") and expired delivery notices.
    public static func liveOpen(_ entries: [InboxDecisionEntry], now: Date) -> [InboxDecisionEntry] {
        visible(entries, now: now).filter { $0.kind != boardKind && !isExpiredNotice($0) }
    }

    /// Count of live open entries matching WebCockpit's `open.open` (`questions + notices`).
    public static func liveOpenCount(_ entries: [InboxDecisionEntry], now: Date) -> Int {
        liveOpen(entries, now: now).count
    }

    /// The visible entries a surface that lists questions and board tickets on its own does not carry:
    /// those whose event ID none of its rows names. Questions and board tickets are left out whatever the
    /// rows name: they have rows of their own, and a question just answered must not come back as a notice
    /// until the list is written again. An unanswerable question is the exception: it is a tile dialog the
    /// user can only confirm in its tile (TC#320), has no question row on the web, yet `liveOpen` counts it.
    public static func notices(
        _ entries: [InboxDecisionEntry], carried: Set<String>, now: Date,
    ) -> [InboxDecisionEntry] {
        liveOpen(entries, now: now).filter {
            !($0.kind == questionKind && $0.answerable) && !carried.contains($0.eventID)
        }
    }
}
