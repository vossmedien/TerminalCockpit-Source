import Foundation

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

    public static func liveOpen(_ entries: [InboxDecisionEntry], now: Date) -> [InboxDecisionEntry] {
        visible(entries, now: now).filter { $0.kind != boardKind && !isExpiredNotice($0) }
    }

    /// Count of live open entries matching WebCockpit's `open.open` (`questions + notices`).
    public static func liveOpenCount(_ entries: [InboxDecisionEntry], now: Date) -> Int {
        liveOpen(entries, now: now).count
    }

    public static func notices(
        _ entries: [InboxDecisionEntry], carried: Set<String>, now: Date,
    ) -> [InboxDecisionEntry] {
        liveOpen(entries, now: now).filter {
            !($0.kind == questionKind && $0.answerable) && !carried.contains($0.eventID)
        }
    }
}
