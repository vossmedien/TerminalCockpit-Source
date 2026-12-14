import Foundation

/// A captured message reference, separate from the user's new instruction and timeline correlation.
public struct OrchestrationChatQuote: Codable, Equatable, Sendable {
    public let id: UUID
    public let role: OrchestrationChatMessage.Role
    public let text: String
    public let provenance: OrchestrationChatMessage.Provenance?
    public let source: String?
    public let isEvent: Bool

    public init(message: OrchestrationChatMessage) {
        id = message.id
        role = message.role
        text = String(message.text.prefix(OrchestrationChatMessage.maximumTextLength))
        provenance = message.provenance
        source = message.sessionOrigin ?? message.originSessionID?.rawValue.uuidString
        isEvent = message.isCockpitEvent
    }
}
