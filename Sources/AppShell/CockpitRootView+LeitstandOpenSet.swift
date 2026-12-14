import BoardFeature
import CockpitInboxFeature
import Foundation
import LeitstandFeature

extension CockpitRootView {
    /// The decision a question row is: its inbox entry, or the tile dialog the list holds for it instead.
    static func leitstandEventID(inbox: String?, tile: String, listed: Set<String>) -> String? {
        if let inbox, listed.contains(inbox) {
            return inbox
        }
        return listed.contains(tile) ? tile : nil
    }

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
