import CompanionAPI
import Foundation
import UserNotifications

/// Banners the user closed with ✕ stay closed: the same question instance or the same session
/// notice does not come back as a banner, also not after a restart. A new question of the session,
/// its next dialog page or another notice rings as before; opening a banner is no dismissal.
/// Before, nothing asked Notification Center to report a dismissal, so a closed banner returned
/// with the next read (user, 30.09.2026).
@MainActor
enum CockpitDismissedNotifications {
    static let key = "cockpit.notifications.dismissed"
    /// Carries the dismissal token in a banner's `userInfo`.
    nonisolated static let tokenKey = "dismissalToken"
    /// A banner without buttons that still reports its dismissal (open-only questions, notices).
    static let plainCategoryIdentifier = "cockpit.plain"
    static let capacity = 500
    static let lifetime: TimeInterval = 14 * 24 * 60 * 60
    /// Where the dismissals are kept; tests use their own suite.
    static var store = UserDefaults.cockpit

    static var plainCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: plainCategoryIdentifier, actions: [], intentIdentifiers: [], options: [.customDismissAction],
        )
    }

    /// One question instance: its notice key (question and dialog page) and when it was asked. The
    /// time may be unknown in one read and known in the next; the key then decides alone.
    static func token(for question: CockpitQuestion) -> String {
        let asked = question.askedAt.map { String(Int($0.timeIntervalSince1970)) } ?? ""
        return "q|" + CockpitQuestionCenter.noticeKey(question) + "#" + asked
    }

    /// One notice: its session, kinds and wording; a notice with a new part is another one.
    static func token(noticeFor sessionID: String, kinds: [String], body: String) -> String {
        "n|" + sessionID + "|" + kinds.joined(separator: "+") + "|" + CompanionQuestion.stableID(for: body)
    }

    static func markDismissed(_ token: String, now: Date = Date()) {
        var entries = entries().filter { now.timeIntervalSince($0.date) < lifetime && $0.token != token }
        entries.append((token, now))
        let kept = entries.suffix(capacity).map { "\($0.date.timeIntervalSince1970)\t\($0.token)" }
        store.set(Array(kept), forKey: key)
        CockpitOrchestrationLog.logger.notice("banner dismissed \(token.prefix(2), privacy: .public)")
    }

    static func isDismissed(_ token: String) -> Bool {
        let stored = Set(entries().map(\.token))
        if stored.contains(token) {
            return true
        }
        // A question token with or without its time matches the other form of the same instance.
        guard token.hasPrefix("q|"), let mark = token.lastIndex(of: "#") else { return false }
        let base = String(token[...mark])
        return token.hasSuffix("#") ? stored.contains { $0.hasPrefix(base) } : stored.contains(base)
    }

    private static func entries() -> [(token: String, date: Date)] {
        (store.stringArray(forKey: key) ?? []).compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let seconds = TimeInterval(parts[0]) else { return nil }
            return (String(parts[1]), Date(timeIntervalSince1970: seconds))
        }
    }
}
