import Foundation
import UserNotifications

extension CockpitJev {
    static func postNotice(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        CockpitNotificationTargets.add(request) { error in
            CockpitOrchestrationLog.logger.notice(
                "\(id, privacy: .public) notice \(error == nil ? "posted" : "failed", privacy: .public)",
            )
        }
    }
}
