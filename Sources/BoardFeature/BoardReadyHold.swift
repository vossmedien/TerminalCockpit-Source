import CoreDomain
import Foundation

public enum BoardReadyHold {
    public static let noStarter = "Wartet auf einen Start: „Starten“ im Leitstand oder der Projektlead; "
        + "nach \(Int(BoardReadyEscalation.defaultPeriod / 3600)) Stunden startet es beim nächsten freien Platz."
    public static let overdueMark = "⚠︎ Überfällig (über \(Int(BoardReadyEscalation.defaultPeriod / 3600)) h in "
        + "„Bereit“, eskaliert)"
    /// The words a full project limit begins with (`BoardWIPReason.projectLimit`), whatever the number.
    static let projectLimitWords = String(BoardWIPReason.projectLimit(limit: 0).text.prefix { $0 != "(" })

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
