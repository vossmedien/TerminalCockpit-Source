import CompanionAPI
import Foundation

public extension CompanionBridge {
    nonisolated static let mirroredChat = 50
    /// Visible Cockpit notices ("Dateiansprüche von Worker … freigegeben") the iPhone keeps.
    nonisolated static let mirroredNotices = 20

    /// The iPhone keeps each conversation's last `mirroredChat` messages: the coordinator's and each
    /// project lead chat's, and Cockpit notices apart. On 26.10.2026 60 of the coordinator's 66 visible
    /// lines were writer-claim notices; one shared window of 50 evicted the user's conversation from the
    /// iPhone in bursts of 26, the same rule the Mac's chat follows since 8d26d338.
    nonisolated static func mirroredChat(_ chat: [CompanionChatMessage]) -> [CompanionChatMessage] {
        let channels = Dictionary(grouping: chat) { message -> String in
            // A worker report the Mac awaits an acknowledgement for stays, as on the Mac and the iPhone.
            if message.workerReportAwaitingAcknowledgement == true {
                return "awaiting"
            }
            if let project = message.targetBinding?.projectID ?? message.projectRequest?.projectID {
                return "project:" + project.uuidString
            }
            // An answer names its request; a coordinator line without one is a Cockpit notice, and
            // agents' traffic does not evict the user's words either, as on the iPhone.
            return message.isInformational || (message.role == .coordinator && message.inReplyTo == nil)
                ? "notice" : "conversation"
        }
        return channels.flatMap { channel, messages in
            let ordered = messages.sorted { $0.createdAt < $1.createdAt }
            return channel == "awaiting" ? ordered[...]
                : ordered.suffix(channel == "notice" ? mirroredNotices : mirroredChat)
        }.sorted { $0.createdAt < $1.createdAt }
    }
}
