import Foundation

/// One open decision as the MCP helper lists it: the Mac inbox's `Entscheidungen` view.
public struct InboxDecisionEntry: Codable, Equatable, Sendable {
    public var eventID: String
    public var kind: String
    public var status: String
    public var title, body: String
    public var sessionID, projectID: String?
    public var eventRevision: Int
    public var groupedCount: Int?
    public var updatedAt: Date
    /// Whether the app can deliver a typed answer to it (an open question of a live tile).
    public var answerable: Bool
    /// The choices of an answerable question in display order, each a text the answer path takes as
    /// that choice; nil for a free-text question and from older writers.
    public var options: [String]?
    public var snoozedUntil: Date?, owed: Bool? // Zurückstellen; owed: its session went on (ClosedQuestionTracker)
    /// True while YOLO answers the question after its owner's grace (W10, #160): it rings for no user, yet
    /// its owner, a worker's lead, answers it here first (#166, #76, #147). Nil otherwise and from older writers.
    public var yoloHeld: Bool?
    /// `Q<n>` (`InboxShortNumbers`, TC#226): the number the inbox card shows and `cockpit_inbox_action`
    /// takes as `short_id`. Nil from older writers.
    public var shortID: String?
    /// How many open orders, tickets or dependent work packages hang on this entry (`InboxImpact`, TC#235).
    /// Nil from older writers.
    public var blockedCount: Int?

    private enum CodingKeys: String, CodingKey {
        case eventID, kind, status, title, body, sessionID, projectID, eventRevision, groupedCount, updatedAt
        case answerable, options, snoozedUntil = "snoozed_until", owed, yoloHeld = "yolo_held"
        case shortID = "short_id", blockedCount = "blocked_count"
    }

    public init(
        eventID: String, kind: String, status: String, title: String, body: String, sessionID: String?,
        projectID: String?, eventRevision: Int, groupedCount: Int?, updatedAt: Date, answerable: Bool,
        options: [String]? = nil, snoozedUntil: Date? = nil, owed: Bool? = nil, blockedCount: Int? = nil,
    ) {
        self.eventID = eventID
        self.kind = kind
        self.status = status
        self.title = title
        self.body = body
        self.sessionID = sessionID
        self.projectID = projectID
        self.eventRevision = eventRevision
        self.groupedCount = groupedCount
        self.updatedAt = updatedAt
        self.answerable = answerable
        self.options = options
        (self.snoozedUntil, self.owed, self.blockedCount) = (snoozedUntil, owed, blockedCount)
    }
}

public struct InboxDecisionSnapshot: Codable, Equatable, Sendable {
    public var writtenAt: Date
    public var entries: [InboxDecisionEntry]
    /// The ledger's next short number when the list was written (`InboxDecisionDesk.publish`): a second floor, so
    /// a lost ledger never gives a closed number again. Nil from older writers.
    public var shortIDNext: Int?

    private enum CodingKeys: String, CodingKey {
        case writtenAt, entries, shortIDNext = "short_id_next"
    }

    public init(writtenAt: Date, entries: [InboxDecisionEntry]) {
        self.writtenAt = writtenAt
        self.entries = entries
    }
}
