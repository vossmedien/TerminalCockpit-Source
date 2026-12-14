import Foundation
import UserNotifications

/// Counts actual, uniquely bound notices, never transport wakes, duplicate deliveries or questions
/// that only report a board ticket (those have their own count in the app).
enum CompanionNotificationBadge {
    static let didReconcile = Notification.Name("CompanionNotificationBadge.didReconcile")
    static func count(
        _ contents: [UNNotificationContent], allowedOccurrences: Set<String>? = nil,
        excludingQuestion: String? = nil,
        excludingOccurrences: Set<String> = [],
    ) -> Int {
        Set(contents.compactMap { content -> String? in
            guard !CompanionNotificationReconciliation.isUnbound(content),
                  let occurrence = CompanionNotificationReconciliation.occurrence(of: content),
                  !excludingOccurrences.contains(occurrence),
                  allowedOccurrences?.contains(occurrence) != false,
                  content.userInfo[CompanionNotificationCategories.boardTicketKey] as? Bool != true
            else { return nil }
            if let excludingQuestion,
               content.userInfo[CompanionNotificationCategories.questionKey] as? String == excludingQuestion {
                return nil
            }
            return occurrence
        }).count
    }

    @MainActor static func deliveredCount() async -> Int {
        await count(UNUserNotificationCenter.current().deliveredNotifications().map(\.request.content))
    }

    /// Remove only the captured OS notices. Open source questions and the durable inbox stay intact.
    @MainActor static func dismiss(_ captured: [UNNotification]) async -> Bool {
        let occurrences = Set(captured
            .compactMap { CompanionNotificationReconciliation.occurrence(of: $0.request.content) })
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: captured.map(\.request.identifier))
        return await reconcile(excludingOccurrences: occurrences)
    }

    /// The incoming notice is not in Notification Center yet. Include it exactly once.
    @MainActor static func prepare(
        _ content: UNMutableNotificationContent,
        delivered: (() async -> [UNNotificationContent])? = nil,
    ) async {
        let delivered = if let delivered {
            await delivered()
        } else {
            await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.content)
        }
        content.badge = NSNumber(value: count(delivered + [content]))
    }

    @MainActor
    @discardableResult
    static func reconcile(
        allowedOccurrences: Set<String>? = nil, excludingQuestion: String? = nil, isCurrent: () -> Bool = { true },
        setBadgeCount: ((Int) async throws -> Void)? = nil,
        excludingOccurrences: Set<String> = [],
        delivered deliveredContents: (() async -> [UNNotificationContent])? = nil,
    ) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let delivered = if let deliveredContents {
            await deliveredContents()
        } else {
            await center.deliveredNotifications().map(\.request.content)
        }
        guard isCurrent() else { return false }
        let badgeCount = count(
            delivered,
            allowedOccurrences: allowedOccurrences,
            excludingQuestion: excludingQuestion,
            excludingOccurrences: excludingOccurrences,
        )
        do {
            if let setBadgeCount {
                try await setBadgeCount(badgeCount)
            } else {
                try await center.setBadgeCount(badgeCount)
            }
            NotificationCenter.default.post(name: didReconcile, object: badgeCount)
            return true
        } catch { return false }
    }
}
