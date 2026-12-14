import Foundation
import VoiceConversationAPI

/// The phone writes one immutable request. Its UUID is also the delivery idempotency key.
public struct CompanionVoiceRequest: CompanionItem {
    public static let kind = CompanionItemKind.voiceRequest
    public static let lifetime: TimeInterval = 5 * 60

    public let request: VoiceBackendRequest
    public let createdAt: Date
    public let expiresAt: Date

    public init(request: VoiceBackendRequest, createdAt: Date = Date()) {
        self.request = request
        self.createdAt = createdAt
        expiresAt = createdAt.addingTimeInterval(Self.lifetime)
    }

    public var itemID: String {
        request.id.uuidString
    }

    public func rejection(level: CompanionAccessLevel, now: Date = Date()) -> String? {
        if now > expiresAt || createdAt > now.addingTimeInterval(60) {
            return "Anfrage abgelaufen."
        }
        if level < (request.targetSessionID == nil ? .answer : .steer) {
            return "Sprachauftrag ist auf dem Mac nicht freigegeben."
        }
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > CompanionCommand.maximumTextLength {
            return "Sprachauftrag ist leer oder zu lang."
        }
        return nil
    }
}

/// A reply always names the exact request and turn; the phone ignores every other turn.
public struct CompanionVoiceReply: CompanionItem {
    public static let kind = CompanionItemKind.voiceReply
    public static let retention: TimeInterval = 24 * 60 * 60
    public let reply: VoiceBackendReply
    public let deliveredAt: Date

    public init(_ reply: VoiceBackendReply, deliveredAt: Date = Date()) {
        self.reply = reply
        self.deliveredAt = deliveredAt
    }

    public var itemID: String {
        reply.requestID.uuidString
    }
}
