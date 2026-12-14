import CompanionAPI
import Foundation

extension CompanionSync {
    /// Preserve the known bounded window only within the same native source identity. Explicit
    /// deletions still remove records; changing account/thread starts a separate conversation.
    /// Read the last applied envelope, including earlier versions in the same paginated sync.
    /// The observable sessions projection is rebuilt only after that entire batch is applied.
    func retainingSessionHistory(
        _ envelope: CompanionEnvelope, previous previousEnvelope: CompanionEnvelope?,
    ) -> CompanionEnvelope {
        guard let incoming = try? envelope.decode(CompanionSessionSnapshot.self),
              let previous = try? previousEnvelope?.decode(CompanionSessionSnapshot.self),
              incoming.sessionID == previous.sessionID,
              incoming.sourceAccountID == previous.sourceAccountID,
              incoming.sourceThreadID == previous.sourceThreadID,
              incoming.binding?.projectID == previous.binding?.projectID,
              incoming.binding?.historyAccountID == previous.binding?.historyAccountID,
              incoming.provider == previous.provider
        else { return envelope }
        var retained = incoming
        retained.messages = CompanionMessageHistory.merge(previous.messages, incoming: incoming.messages)
        return (try? CompanionEnvelope.encode(retained, updatedAt: envelope.updatedAt)) ?? envelope
    }
}
