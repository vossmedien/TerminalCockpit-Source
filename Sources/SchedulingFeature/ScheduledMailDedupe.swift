import AutomationDomain
import Foundation

/// A recurring "newest mail" check must not implement the same mail twice: a mail an earlier run
/// of the plan already handed to a session is skipped, also as a copy in another mailbox (same
/// Message-ID). A newer mail that answers a handled one is new work and goes out, marked as a reply.
public enum ScheduledMailDedupe {
    public enum Decision: Equatable, Sendable {
        case deliver
        case reply(to: MailMessageSnapshot)
        case alreadyHandled(by: ScheduledRun)
    }

    /// Runs whose mail reached, or may have reached, a session.
    static let handledStatuses: Set<ScheduledRun.Status> = [
        .sending, .queued, .accepted, .working, .resultSubmitted, .verified, .deliveryUnknown,
    ]

    public static func decision(
        for message: MailMessageSnapshot,
        run: ScheduledRun,
        earlier: [ScheduledRun],
    ) -> Decision {
        let handled = earlier.filter {
            $0.id != run.id && $0.scheduleID == run.scheduleID && handledStatuses.contains($0.status)
                && $0.resolvedMail != nil
        }
        if let previous = handled.first(where: { $0.resolvedMail.map { isSameMessage($0, message) } == true }) {
            return .alreadyHandled(by: previous)
        }
        let answered = repliedMessageIDs(of: message)
        if let original = handled.compactMap(\.resolvedMail).first(where: { mail in
            mail.reference.internetMessageID.map { answered.contains(normalized($0)) } == true
        }) {
            return .reply(to: original)
        }
        return .deliver
    }

    static func isSameMessage(_ lhs: MailMessageSnapshot, _ rhs: MailMessageSnapshot) -> Bool {
        if lhs.reference == rhs.reference {
            return true
        }
        guard let left = lhs.reference.internetMessageID, let right = rhs.reference.internetMessageID else {
            return false
        }
        return normalized(left) == normalized(right) && !normalized(left).isEmpty
    }

    /// Message-IDs named in In-Reply-To and References, without angle brackets and case.
    static func repliedMessageIDs(of message: MailMessageSnapshot) -> Set<String> {
        let values = message.headers.filter { ["in-reply-to", "references"].contains($0.key.lowercased()) }.values
        let ids = values.flatMap { $0.split(whereSeparator: { $0.isWhitespace || $0 == "," }) }
        return Set(ids.map { normalized(String($0)) }.filter { !$0.isEmpty })
    }

    static func normalized(_ messageID: String) -> String {
        messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n")).lowercased()
    }
}
