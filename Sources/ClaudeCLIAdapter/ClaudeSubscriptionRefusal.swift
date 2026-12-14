import Foundation

public extension ClaudeTranscript {
    /// Claude Code may not use the account's subscription ("can't use your Claude subscription, usually because
    /// a payment is past due", TC#165) and did no work since.
    struct SubscriptionRefusal: Equatable, Sendable {
        /// When the refusal was written; nil for a record without a date.
        public let at: Date?
        /// The user channel message (`origin.msg_id`) the refusal answered; nil for a typed prompt.
        public let messageID: String?

        public init(at: Date?, messageID: String?) {
            self.at = at
            self.messageID = messageID
        }
    }
}

/// Follows the subscription refusal (`ClaudeUsageLimitNotice.isSubscriptionRefusal`) with the user channel
/// message it answered, which a switch delivers again; the next real answer ends it.
struct SubscriptionRefusalTracker {
    private(set) var refusal: ClaudeTranscript.SubscriptionRefusal?
    /// The last user channel message (`origin.msg_id`), so a refusal names the message it refused.
    private var lastPeerMessageID: String?

    mutating func observe(_ record: [String: Any], date: Date?) {
        // The user's own message, as the conversation's peer record or as a command queued into a running turn.
        if ClaudePeerTranscript.userMessage(of: record) != nil {
            lastPeerMessageID = ClaudePeerTranscript.messageID(of: record)
            return
        }
        switch record["type"] as? String {
        case "user":
            let text = GoalMarkers.text(of: record)
            // Another peer's message (a report, a note) or a typed prompt: a refusal after it refused no
            // message of the user's channel.
            if ClaudePeerTranscript.messageID(of: record) != nil
                || (record["isMeta"] as? Bool != true && !text.isEmpty && !text.hasPrefix("<")) {
                lastPeerMessageID = nil
            }
        case "attachment":
            if ClaudePeerTranscript.messageID(of: record) != nil {
                lastPeerMessageID = nil
            }
        case "assistant":
            if !GoalMarkers.isSynthetic(record) {
                // A real answer: the message before it was answered, not refused.
                refusal = nil
                lastPeerMessageID = nil
                return
            }
            let text = GoalMarkers.text(of: record).trimmingCharacters(in: .whitespacesAndNewlines)
            if ClaudeUsageLimitNotice.isSubscriptionRefusal(text, error: record["error"] as? String) {
                refusal = .init(at: date, messageID: lastPeerMessageID)
            }
        default: break
        }
    }
}
