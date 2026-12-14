import Foundation

/// A durable text entry. Audio stays in memory and is never part of this contract.
public struct VoiceConversationMessage: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant }

    public let id: UUID
    public let role: Role
    public var text: String
    public let createdAt: Date
    public var interrupted: Bool
    /// What the voice actually said for a backend result, shown under its full text.
    public var spoken: String?

    public init(id: UUID = UUID(), role: Role, text: String, createdAt: Date = Date(), interrupted: Bool = false) {
        self.id = id
        self.role = role
        self.text = String(text.prefix(4000))
        self.createdAt = createdAt
        self.interrupted = interrupted
    }
}

/// UUIDs survive network retries; provider delegation identifiers stay within the audio session.
public struct VoiceBackendRequest: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let conversationID: UUID
    public let turnID: UUID
    public let targetSessionID: UUID?
    public let text: String

    public init(
        id: UUID = UUID(), conversationID: UUID, turnID: UUID,
        targetSessionID: UUID? = nil, text: String,
    ) {
        self.id = id
        self.conversationID = conversationID
        self.turnID = turnID
        self.targetSessionID = targetSessionID
        self.text = text
    }
}

/// Submitted means transport confirmed delivery, never that the requested work is complete.
public struct VoiceBackendReply: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case answered, submitted, rejected, failed }

    public let requestID: UUID
    public let conversationID: UUID
    public let turnID: UUID
    public let status: Status
    public let text: String

    public init(request: VoiceBackendRequest, status: Status, text: String) {
        requestID = request.id
        conversationID = request.conversationID
        turnID = request.turnID
        self.status = status
        self.text = VoiceTextLimit.prefix(text, utf8Bytes: 6000)
    }

    public func matches(_ request: VoiceBackendRequest) -> Bool {
        requestID == request.id && conversationID == request.conversationID && turnID == request.turnID
    }
}
