import CompanionAPI
import UIKit
import UserNotifications

final class CompanionAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil,
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Dialog notifications still shown keep their option buttons across a launch; setting the
        // fixed categories alone first wiped those buttons.
        Task { await center.setNotificationCategories(CompanionNotificationCategories.keptCategories()) }
        application.registerForRemoteNotifications()
        // The measurement notes the network a command left on; the monitor needs a moment to know it.
        _ = CompanionNetworkKind.shared
        CompanionEnvironment.shared.observeTyping()
        return true
    }

    /// Completion-handler variants on purpose: UIKit must get these callbacks back on the main
    /// thread; the async variants resumed off it and crashed the app when a notification was tapped.
    func application(
        _: UIApplication, didReceiveRemoteNotification _: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping @Sendable (UIBackgroundFetchResult) -> Void,
    ) {
        Task { @MainActor in
            let environment = CompanionEnvironment.shared
            // The receipts zone's silent push (TC#59), or any other: read the receipts too.
            environment.sync.requestReceipts()
            await environment.sync.refresh(restarting: true)
            if UIApplication.shared.applicationState != .active {
                await environment.commands.postReceiptNotices()
                await environment.commands.recordShownReceiptNotices()
            }
            completionHandler(.newData)
        }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void,
    ) {
        let presentation = CompanionNotificationPresentation(notification.request.content)
        presentation.present(complete: completionHandler) {
            let sync = CompanionEnvironment.shared.sync
            await sync.refresh()
            return (sync.notificationQuestions, sync.notificationsCurrent)
        }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void,
    ) {
        let info = response.notification.request.content.userInfo
        let questionID = info[CompanionNotificationCategories.questionKey] as? String
        let sessionID = (info[CompanionNotificationCategories.sessionKey] as? String).flatMap(UUID.init)
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let action = response.actionIdentifier
        let page = info[CompanionNotificationCategories.pageKey] as? String
        let askedAt = (info[CompanionNotificationCategories.askedAtKey] as? Double)
            .map(Date.init(timeIntervalSince1970:))
        if info[CompanionCommands.receiptChatKey] as? Bool == true,
           response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            // A refused global chat: its words wait in the conversation.
            Task { @MainActor in
                let router = CompanionEnvironment.shared.router
                router.tab = .conversations
                router.conversationPath = [.orchestrator]
                completionHandler()
            }
            return
        }
        Task { @MainActor in
            await CompanionEnvironment.shared.handle(
                action: action, questionID: questionID, sessionID: sessionID, text: text, page: page,
                askedAt: askedAt,
            )
            completionHandler()
        }
    }
}

// MARK: - Receipt notices (TC#59)

extension CompanionCommands {
    /// Marks a notice about a global chat's receipt; a tap opens the conversations.
    nonisolated static let receiptChatKey = "receiptChat"

    /// After a refresh in the background: a global chat the Mac refused rings once. The Mac notifies only
    /// messages to a session (ADR 0022); an unclear outcome rings nowhere, it may have run.
    func postReceiptNotices(now: Date = Date(), defaults: UserDefaults = CompanionAppGroup.defaults) async {
        var notified = defaults.stringArray(forKey: Self.receiptNoticesKey) ?? []
        let due = outbox.filter { entry in
            guard !entry.isProjectChat, !notified.contains(entry.plannedCommandID.uuidString),
                  let receipt = sync.receipts[entry.plannedCommandID], receipt.stage == .rejected else { return false }
            return now.timeIntervalSince(receipt.updatedAt) < Self.receiptWindow
        }
        guard !due.isEmpty else { return }
        for entry in due {
            let id = entry.plannedCommandID
            let label = CompanionCommand.Action.chat.deliveryLabel(target: nil)
            let content = CompanionNotificationReconciliation.unsentContent(
                for: id, title: String(localized: "Nicht zugestellt: \(label)"),
                reason: sync.receipts[id]?.reason?.label ?? String(localized: "Abgelehnt"),
            )
            content.userInfo[Self.receiptChatKey] = true
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "receipt.\(id.uuidString)", content: content, trigger: nil),
            )
            notified.append(id.uuidString)
            if let measurementLog {
                PushLog.recordNotice(id, at: Date(), in: measurementLog)
            }
        }
        defaults.set(Array(notified.suffix(100)), forKey: Self.receiptNoticesKey)
    }

    /// The Mac's receipt notices (`receipt-<command ID>` milestones) that iOS showed, with the time it
    /// showed them, for the measurement.
    func recordShownReceiptNotices() async {
        guard let measurementLog else { return }
        let prefix = "receipt-"
        for notification in await UNUserNotificationCenter.current().deliveredNotifications() {
            guard let milestone = notification.request.content
                .userInfo[CompanionNotificationCategories.milestoneKey] as? String,
                milestone.hasPrefix(prefix), let id = UUID(uuidString: String(milestone.dropFirst(prefix.count)))
            else { continue }
            PushLog.recordNotice(id, at: notification.date, in: measurementLog)
        }
    }
}
