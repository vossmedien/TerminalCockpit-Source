import BoardFeature
import CockpitInboxFeature
import Foundation
import LeitstandFeature

/// TC#179: the web dashboard's share of the one open set (`InboxOpenSet`) and why a "Bereit" ticket waits.
extension CockpitRootView {
    /// The decision a question row is: its inbox entry, or the tile dialog the list holds for it instead.
    static func leitstandEventID(inbox: String?, tile: String, listed: Set<String>) -> String? {
        if let inbox, listed.contains(inbox) {
            return inbox
        }
        return listed.contains(tile) ? tile : nil
    }

    /// TC#179: the open decisions no question row carries (stalls, results), and how many ring in all;
    /// both from the list `cockpit_inbox_decisions` reads, under its rule (`InboxOpenSet`). Nil before
    /// the list is first written, so no client takes an empty answer for "nothing open".
    func leitstandOpenEntries(
        _ questions: [LeitstandQuestionRow], now: Date,
    ) -> (notices: [LeitstandNotice], open: Int)? {
        guard let entries = CockpitInboxHygieneClock.lastPublished else { return nil }
        let projects = Dictionary(
            projectController.projects.map { ($0.id.rawValue.uuidString.lowercased(), $0.name) },
            uniquingKeysWith: { first, _ in first },
        )
        let notices = InboxOpenSet.notices(entries, carried: Set(questions.compactMap(\.eventID)), now: now)
        let open = InboxOpenSet.liveOpenCount(entries, now: now)
        return (notices.map { Self.leitstandNotice($0, projects: projects) }, open)
    }

    static func leitstandNotice(_ entry: InboxDecisionEntry, projects: [String: String]) -> LeitstandNotice {
        var notice = LeitstandNotice(
            eventID: entry.eventID, kind: entry.kind, status: entry.status,
            title: leitstandText(entry.title, limit: 200), text: leitstandText(entry.body), updatedAt: entry.updatedAt,
        )
        notice.project = entry.projectID.flatMap { projects[$0.lowercased()] }
        notice.sessionID = entry.sessionID
        notice.shortID = entry.shortID
        return notice
    }

    /// TC#179: why a "Bereit" item does not move, by the start check of the button (`disabledReason`).
    static func leitstandStartHold(
        _ entry: BoardOverviewEntry, among entries: [BoardOverviewEntry], stopped: Bool,
        projectStopped: Bool = false, limits: BoardWIPLimitSettings,
    ) -> String? {
        guard entry.item.column == .bereit else { return nil }
        let refusal = CockpitBoardStart.disabledReason(
            for: entry, among: entries, stopped: stopped, projectStopped: projectStopped, limits: limits,
        )
        let limit = limits.limit(forRepository: entry.item.reference.repository)
        return BoardReadyHold.reason(
            for: entry, among: entries, refusal: refusal, limit: limit, idle: CockpitBoardSlotHolders.idle,
        )
    }
}
