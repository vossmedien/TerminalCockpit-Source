import Foundation

/// Changes attention only. It never answers a question or changes the source's work status.
public struct CompanionInboxMutation: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case ignore, restore, markRead, markUnread, archive, snooze
    }

    public let eventID: String
    public let eventRevision: Int
    public let dispositionRevision: Int
    public let operation: Operation
    public let snoozedUntil: Date?

    public init(
        eventID: String, eventRevision: Int, dispositionRevision: Int,
        operation: Operation, snoozedUntil: Date? = nil,
    ) {
        self.eventID = eventID
        self.eventRevision = eventRevision
        self.dispositionRevision = dispositionRevision
        self.operation = operation
        self.snoozedUntil = snoozedUntil
    }

    public func isValid(now: Date) -> Bool {
        guard !eventID.isEmpty, eventID.utf8.count <= 4096, !eventID.utf8.contains(0),
              eventRevision >= 0, dispositionRevision >= 0,
              dispositionRevision < Int.max else { return false }
        if operation == .snooze {
            guard let snoozedUntil else { return false }
            return snoozedUntil.timeIntervalSince1970.isFinite && snoozedUntil > now
        }
        return snoozedUntil == nil
    }
}
