/// Experimental persisted-item pagination exposed by the native app-server.
public struct ThreadItemsListParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let turnId: String?
    public let cursor: String?
    public let limit: Int?
    public let sortDirection: ThreadTurnsSortDirection?

    public init(
        threadId: String, turnId: String? = nil, cursor: String? = nil,
        limit: Int? = nil, sortDirection: ThreadTurnsSortDirection? = nil,
    ) {
        self.threadId = threadId
        self.turnId = turnId
        self.cursor = cursor
        self.limit = limit.map { min(max($0, 1), ThreadTurnsListParams.maximumPageSize) }
        self.sortDirection = sortDirection
    }
}

public struct ThreadItemEntry: Codable, Equatable, Sendable {
    public let turnId: String
    public let item: JSONValue
    public let startedAtMs: Int64?
    public let completedAtMs: Int64?
}

public struct ThreadItemsListResult: Codable, Equatable, Sendable {
    public let data: [ThreadItemEntry]
    public let nextCursor: String?
    public let backwardsCursor: String?

    /// Validates page/entry metadata with the existing Codable contract while retaining the
    /// already decoded item trees. Large tool bodies never enter a second JSON round-trip.
    public static func retainingItems(from value: JSONValue) throws -> Self {
        guard var fields = value.objectValue, let entries = fields["data"]?.arrayValue else {
            return try value.decode(Self.self)
        }
        let projected = entries.map(itemMetadata)
        fields["data"] = .array(projected.map(\.metadata))
        let metadata = try JSONValue.object(fields).decode(Self.self)
        let data = zip(metadata.data, projected).map { entry, original in
            ThreadItemEntry(
                turnId: entry.turnId, item: original.item,
                startedAtMs: entry.startedAtMs, completedAtMs: entry.completedAtMs,
            )
        }
        return Self(data: data, nextCursor: metadata.nextCursor, backwardsCursor: metadata.backwardsCursor)
    }

    private static func itemMetadata(_ value: JSONValue) -> (metadata: JSONValue, item: JSONValue) {
        guard var fields = value.objectValue else { return (value, .null) }
        let item = fields["item"] ?? .null
        // Keep an absent required item absent, so Codable still rejects it. Explicit null is
        // a valid JSONValue and must remain distinct from a missing field.
        if fields["item"] != nil {
            fields["item"] = .null
        }
        return (.object(fields), item)
    }
}
