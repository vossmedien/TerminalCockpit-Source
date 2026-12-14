import Foundation

/// Question banners stay in Notification Center until something removes them. Only an answer given
/// through the Cockpit did; a question answered in the terminal, or closed before a restart, left
/// its banner behind, and answering a newer one of the same session brought the old one up again,
/// where a reply went nowhere. The Cockpit withdraws every question banner no session shows.
@MainActor
enum CockpitStaleQuestionNotifications {
    static let interval: TimeInterval = 60
    /// After launch the sessions' questions are read first, so no open question looks closed.
    static let settle: TimeInterval = 120
    /// A banner just posted may belong to a question read a moment ago.
    static let minimumAge: TimeInterval = 30

    struct Banner: Equatable {
        let identifier: String
        let questionID: String?
        let date: Date
    }

    /// Every minute; while a banner waits out its grace, as soon as the grace may be over.
    static func sweepIsDue(now: Date, since start: Date, lastSweep: Date?, pending: Bool = false) -> Bool {
        guard now.timeIntervalSince(start) >= settle else { return false }
        let wait = pending ? ClosedQuestionTracker.closedAfter : interval
        return lastSweep.map { now.timeIntervalSince($0) >= wait } ?? true
    }

    /// Question banners whose question is not open; other notices (goals, milestones) stay. A session's
    /// banner (`CockpitQuestionNotifications.identifier`) stays while any question of the session is
    /// open. A banner of the earlier kind, one per question, goes once its session has one of its own.
    /// `closedSince` holds when the question of each banner was first found closed: a banner goes
    /// once its question stayed closed for `ClosedQuestionTracker.closedAfter`, as on the closure
    /// path. The sweep took banners 4 and 10 s after their question left a read (30.09.2026), and a
    /// read that missed an open question would have taken its banner for good, as the question
    /// counts as announced.
    static func stale(
        _ banners: [Banner], open: Set<String>, now: Date, closedSince: inout [String: Date],
    ) -> [String] {
        let openSessions = Set(open.map(session(of:)))
        let sessionBanners = Set(banners.filter(isSessionBanner).compactMap { $0.questionID.map(session(of:)) })
        var closed: [String: Date] = [:]
        let stale = banners.filter { banner in
            guard let questionID = banner.questionID, now.timeIntervalSince(banner.date) >= minimumAge
            else { return false }
            let session = session(of: questionID)
            if !isSessionBanner(banner), sessionBanners.contains(session) {
                return true
            }
            let isOpen = isSessionBanner(banner) ? openSessions.contains(session) : open.contains(questionID)
            guard !isOpen else { return false }
            let since = closedSince[banner.identifier] ?? now
            closed[banner.identifier] = since
            return now.timeIntervalSince(since) >= ClosedQuestionTracker.closedAfter
        }.map(\.identifier)
        closedSince = closed.filter { !stale.contains($0.key) }
        return stale
    }

    private static func isSessionBanner(_ banner: Banner) -> Bool {
        banner.identifier.hasPrefix(CockpitQuestionNotifications.sessionIdentifierPrefix)
    }

    /// A question's ID begins with its session's (`CockpitQuestion.id`).
    private static func session(of questionID: String) -> String {
        questionID.split(separator: "|", maxSplits: 1).first.map(String.init) ?? questionID
    }
}
