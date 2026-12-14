import Foundation

/// The steps of a TCPPAIR2 pairing (ADR 0036) as they travel between the devices.
public enum CompanionPairingStep: String, CaseIterable, Sendable {
    case offer, join, reveal, macConfirmation, phoneConfirmation
}

/// One pairing message as the channel delivers it. The bytes are public by design; the channel
/// is untrusted and authenticity comes from the committed code comparison on both devices.
public struct CompanionPairingPost: Equatable, Sendable {
    public let pairID: UUID
    public let step: CompanionPairingStep
    public let bytes: Data
    public let postedAt: Date

    public init(pairID: UUID, step: CompanionPairingStep, bytes: Data, postedAt: Date) {
        self.pairID = pairID
        self.step = step
        self.bytes = bytes
        self.postedAt = postedAt
    }
}

/// Carries pairing messages; no content, command or authority travels here.
public protocol CompanionPairingChannel: Sendable {
    func post(_ post: CompanionPairingPost) async throws
    /// Every current message, newest last; old attempts are pruned by the channel.
    func posts() async throws -> [CompanionPairingPost]
    /// Removes one attempt's messages after it completed, failed or expired.
    func clear(pairID: UUID) async throws
    /// Removes every pairing message; the Mac calls it before a new offer, so at most one attempt is open.
    func clearAll() async throws
}
