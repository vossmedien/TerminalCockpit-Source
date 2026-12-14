public enum ThreadTurnsSortDirection: String, Codable, CaseIterable, Equatable, Sendable {
    case ascending = "asc"
    case descending = "desc"
}

public enum ThreadTurnItemsView: String, Codable, CaseIterable, Equatable, Sendable {
    case notLoaded
    case summary
    case full
}

public struct ThreadTurnsListParams: Codable, Equatable, Sendable {
    public static let maximumPageSize = 100

    public let threadId: String
    public let cursor: String?
    public let limit: Int?
    public let sortDirection: ThreadTurnsSortDirection?
    public let itemsView: ThreadTurnItemsView?

    public init(
        threadId: String,
        cursor: String? = nil,
        limit: Int? = nil,
        sortDirection: ThreadTurnsSortDirection? = nil,
        itemsView: ThreadTurnItemsView? = nil,
    ) {
        self.threadId = threadId
        self.cursor = cursor
        self.limit = limit.map { min(max($0, 1), Self.maximumPageSize) }
        self.sortDirection = sortDirection
        self.itemsView = itemsView
    }
}

public struct ThreadTurnsListResult: Codable, Equatable, Sendable {
    public let data: [TurnRecord]
    public let nextCursor: String?
    public let backwardsCursor: String?
}
