import CompanionAPI
import UserNotifications

extension CompanionSync {
    /// Reconcile pending and delivered notices. Failed posts retain the mirrored question for
    /// the next complete refresh; an unbound generic never becomes a second visible alert.
    static func removeStaleNotifications(
        open: Set<String>, milestones: Set<String>, replacingGenericWith questions: [CompanionQuestion],
        isCurrent: () -> Bool = { true },
    ) async {
        await CompanionNotificationReconciliation.removeStaleNotifications(
            open: open, milestones: milestones, questions: questions, isCurrent: isCurrent,
        )
    }

    /// A question answered or marked done on this iPhone takes all its delivered/pending notices along.
    static func removeNotifications(forQuestion questionID: String) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications().map(\.request)
        let pending = await center.pendingNotificationRequests()
        func matching(_ request: UNNotificationRequest) -> Bool {
            request.content.userInfo[CompanionNotificationCategories.questionKey] as? String == questionID
        }
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter(matching).map(\.identifier))
        center.removePendingNotificationRequests(withIdentifiers: pending.filter(matching).map(\.identifier))
        await CompanionNotificationBadge.reconcile(excludingQuestion: questionID)
    }
}
