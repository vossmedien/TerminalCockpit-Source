import Foundation

public struct VoiceConversationRecord: Codable, Equatable, Sendable {
    public struct Target: Codable, Equatable, Sendable {
        public var sessionID: UUID?
        public var name: String
        public var selectedAt: Date

        public init(sessionID: UUID?, name: String, selectedAt: Date = Date()) {
            self.sessionID = sessionID
            self.name = VoiceTextLimit.prefix(name, utf8Bytes: 600)
            self.selectedAt = selectedAt
        }
    }

    public var conversationID: UUID
    public var messages: [VoiceConversationMessage]
    public var requests: [VoiceBackendRequest]
    public var replies: [VoiceBackendReply]
    /// Missing in older histories; a present target with no session ID explicitly means Orchestrator.
    public var selectedTarget: Target?

    public init(conversationID: UUID = UUID()) {
        self.conversationID = conversationID
        messages = []
        requests = []
        replies = []
    }

    public var bounded: Self {
        var result = self
        result.messages = messages.suffix(60).map { message in
            var copy = message
            copy.text = VoiceTextLimit.prefix(message.text, utf8Bytes: 3000)
            return copy
        }
        result.requests = Array(requests.suffix(30))
        result.replies = Array(replies.suffix(30))
        if let target = selectedTarget {
            result.selectedTarget = Target(
                sessionID: target.sessionID,
                name: target.name,
                selectedAt: target.selectedAt,
            )
        }
        return result
    }

    /// Preserve a local reply that completed after audio and its cloud lease were closed.
    /// Recovery never dispatches an old request again.
    public func mergingLocal(_ local: Self) -> Self {
        guard conversationID == local.conversationID else { return adoptingTurns(of: local) }
        var result = self
        if let target = local.selectedTarget,
           result.selectedTarget == nil || target.selectedAt > (result.selectedTarget?.selectedAt ?? .distantPast) {
            result.selectedTarget = target
        }
        for message in local.messages {
            if let index = result.messages.firstIndex(where: { $0.id == message.id }) {
                if message.text.count > result.messages[index].text.count {
                    result.messages[index].text = message.text
                }
                result.messages[index].interrupted = result.messages[index].interrupted || message.interrupted
                if (message.spoken?.count ?? 0) > (result.messages[index].spoken?.count ?? 0) {
                    result.messages[index].spoken = message.spoken
                }
            } else {
                result.messages.append(message)
            }
        }
        result.messages.sort { $0.createdAt < $1.createdAt }
        for request in local.requests where !result.requests.contains(where: { $0.id == request.id }) {
            result.requests.append(request)
        }
        for reply in local.replies where !result.replies.contains(where: { $0.requestID == reply.requestID }) {
            guard result.requests.contains(where: { reply.matches($0) }) else { continue }
            result.replies.append(reply)
        }
        return result.bounded
    }

    /// Another conversation's turns join this one as text, so a conversation held on one device
    /// does not erase what was said on another. Its requests and replies belong to their own
    /// conversation and stay out; nothing is dispatched again.
    private func adoptingTurns(of other: Self) -> Self {
        var result = self
        let known = Set(result.messages.map(\.id))
        result.messages += other.messages.filter { !known.contains($0.id) }
        result.messages.sort { $0.createdAt < $1.createdAt }
        return result.bounded
    }
}
