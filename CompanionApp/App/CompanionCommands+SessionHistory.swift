import CompanionAPI
import Foundation

extension CompanionCommands {
    /// Instructions and actual question answers use the existing persisted delivery ledger.
    /// Dismissing a global banner does not delete the user's words from their session.
    func sessionInstructions(_ sessionID: UUID) -> [TrackedDelivery] {
        deliveries.filter {
            $0.command.sessionID == sessionID && $0.sessionMessageText != nil
        }.sorted { $0.command.createdAt > $1.command.createdAt }
    }
}

extension TrackedDelivery {
    /// Only words actually sent by the user, and whether a picture went with them; choices and
    /// decisions do not invent message text.
    var sessionMessageText: String? {
        guard command.action.sessionAction == .instructSession || command.action == .answerQuestion else { return nil }
        let text = command.text ?? ""
        let words = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard command.imageDigest != nil else { return words ? text : nil }
        let picture = String(localized: "[Bild angehängt]")
        return words ? text + "\n" + picture : picture
    }
}

enum SessionTimelineEntry: Identifiable {
    case agent(CompanionSessionSnapshot.Message)
    case outgoing(TrackedDelivery)

    var id: String {
        switch self {
        case let .agent(message): "agent:\(message.stableKey)"
        case let .outgoing(delivery): "command:\(delivery.id.uuidString)"
        }
    }

    var date: Date {
        switch self {
        case let .agent(message): message.at
        case let .outgoing(delivery): delivery.command.createdAt
        }
    }

    static func merged(
        messages: [CompanionSessionSnapshot.Message], outgoing: [TrackedDelivery],
    ) -> [SessionTimelineEntry] {
        (messages.map(agent) + outgoing.map(Self.outgoing)).sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
        }
    }
}
