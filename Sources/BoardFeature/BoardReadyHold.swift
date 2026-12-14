import CoreDomain
import Foundation

/// Why a "Bereit" item stays where it is (TC#179): the "Starten" button or a project lead moves it, and the
/// start check (`CockpitBoardStart.disabledReason`) may refuse it. Only a ticket overdue for a day starts on
/// its own at the next free slot, and its row carries `overdueMark` (TC#255).
/// The row names the reason instead of the next missing proof, so nothing lies still without one. The
/// start logic itself is unchanged.
public enum BoardReadyHold {
    public static let noStarter = "Wartet auf einen Start: „Starten“ im Leitstand oder der Projektlead; "
        + "nach \(Int(BoardReadyEscalation.defaultPeriod / 3600)) Stunden startet es beim nächsten freien Platz."
    /// The visible mark of a ticket overdue in "Bereit" (TC#255), in front of its reason.
    public static let overdueMark = "⚠︎ Überfällig (über \(Int(BoardReadyEscalation.defaultPeriod / 3600)) h in "
        + "„Bereit“, eskaliert)"
    /// The words a full project limit begins with (`BoardWIPReason.projectLimit`), whatever the number.
    static let projectLimitWords = String(BoardWIPReason.projectLimit(limit: 0).text.prefix { $0 != "(" })

    /// The reason for a "Bereit" item, nil in any other column. `refusal` is what the start check says
    /// now; with none, the item only waits for someone to start it. A full project limit names the tickets
    /// whose active worker holds a slot (`BoardWIPLimits.counts` with `idle`, TC#282); when fewer than `limit`
    /// hold one, a lead's reservations fill the rest. With `now`, an overdue item's
    /// reason begins with `overdueMark`; without, the bare reason (the escalation's own text).
    public static func reason(
        for entry: BoardOverviewEntry, among entries: [BoardOverviewEntry], refusal: String?, limit: Int? = nil,
        now: Date? = Date(), idle: Set<String> = [],
    ) -> String? {
        guard entry.item.column == .bereit else { return nil }
        let bare = bareReason(for: entry, among: entries, refusal: refusal, limit: limit, idle: idle)
        guard let now, !BoardReadyEscalation.overdue([entry.item], now: now).isEmpty else { return bare }
        return overdueMark + ": " + bare
    }

    private static func bareReason(
        for entry: BoardOverviewEntry, among entries: [BoardOverviewEntry], refusal: String?, limit: Int?,
        idle: Set<String>,
    ) -> String {
        guard let refusal else { return noStarter }
        // The same count the start check makes (`BoardWIPLimits.counts`, TC#282), excluding delivered (TC#279):
        // only active workers.
        let repository = entry.item.reference.repository
        let running = entries.filter {
            $0.item.reference.repository == repository && BoardWIPLimits.counts($0.item, idle: idle)
        }
        guard !running.isEmpty, refusal.hasPrefix(projectLimitWords) else { return refusal }
        let numbers = running.map(\.item.reference.number).sorted().map { "#\($0)" }
        var detail = "\(running.count) mit aktivem Worker in „In Arbeit“ (" + numbers.joined(separator: ", ") + ")"
        if let limit, running.count < limit {
            detail += ", der Rest für Aufträge von Leads reserviert"
        }
        return "\(refusal): \(detail)."
    }
}
