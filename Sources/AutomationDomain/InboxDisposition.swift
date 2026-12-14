import Foundation

/// User attention is independent of the underlying question or work status.
public struct InboxDisposition: Codable, Equatable, Sendable {
    public enum Visibility: String, Codable, CaseIterable, Sendable {
        case normal, ignored, archived
    }

    public let eventID: String
    public var visibility: Visibility
    public var readAt: Date?
    public var snoozedUntil: Date?
    public var updatedAt: Date
    public var revision: Int
    /// Equal failures this entry stands for (`InboxHygiene`); nil means one.
    public var groupedCount: Int?
    /// Set when the user brings an archived entry back; hygiene never archives it again.
    public var restoredAt: Date?

    public init(
        eventID: String, visibility: Visibility = .normal, readAt: Date? = nil,
        snoozedUntil: Date? = nil, updatedAt: Date = Date(), revision: Int = 0,
        groupedCount: Int? = nil, restoredAt: Date? = nil,
    ) {
        self.eventID = eventID
        self.visibility = visibility
        self.readAt = readAt
        self.snoozedUntil = snoozedUntil
        self.updatedAt = updatedAt
        self.revision = revision
        self.groupedCount = groupedCount
        self.restoredAt = restoredAt
    }

    public func suppressesAttention(at date: Date) -> Bool {
        visibility != .normal || snoozedUntil.map { $0 > date } == true
    }
}

public struct InboxItem: Equatable, Identifiable, Sendable {
    public let event: InboxEvent
    public let disposition: InboxDisposition
    public var id: String {
        event.id
    }

    public var isUnread: Bool {
        disposition.readAt == nil
    }

    public init(event: InboxEvent, disposition: InboxDisposition) {
        self.event = event
        self.disposition = disposition
    }
}

public enum AutomationStoreError: Error, Equatable, Sendable {
    case notFound
    case revisionConflict(expected: Int, actual: Int)
    case invalidInput(String)
    case identityConflict
    case unavailable
}
