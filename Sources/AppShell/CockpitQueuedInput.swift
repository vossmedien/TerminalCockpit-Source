import CryptoKit
import Foundation

/// Queue identity is the intent, not its text. Identical instructions may be distinct actions.
struct CockpitQueuedInput: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let sender: SessionInputSender
    let nativeIntentID: String?
    let legacyDeliveryUncertain: Bool
    /// When the input began waiting. Missing in older stored queues; those count from app start so
    /// they cannot wait forever without ever expiring.
    let queuedAt: Date?

    init(
        id: UUID = UUID(), text: String, sender: SessionInputSender, nativeIntentID: String? = nil,
        legacyDeliveryUncertain: Bool = false, queuedAt: Date? = Date(),
    ) {
        self.id = id
        self.text = text
        self.sender = sender
        self.nativeIntentID = nativeIntentID
        self.legacyDeliveryUncertain = legacyDeliveryUncertain
        self.queuedAt = queuedAt
    }

    static func legacyID(session: String, position: Int, text: String) -> UUID {
        // The old format had no ID. Derive one from its source slot so restarting before the
        // first durable import does not manufacture a second unknown control instruction.
        let data = (try? JSONEncoder().encode([session, String(position), text])) ?? Data()
        let bytes = Array(SHA256.hash(data: data).prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }
}
