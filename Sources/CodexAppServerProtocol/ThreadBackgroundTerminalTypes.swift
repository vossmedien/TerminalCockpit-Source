public struct ThreadBackgroundTerminalsListParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let cursor: String?
    public let limit: Int

    public init(threadId: String, cursor: String? = nil, limit: Int = 100) {
        self.threadId = threadId
        self.cursor = cursor
        self.limit = limit
    }
}

public struct ThreadBackgroundTerminal: Codable, Equatable, Sendable {
    public let itemId: String
    public let processId: String
    public let command: String
    public let cwd: String
    public let osPid: UInt32?
    public let cpuPercent: Double?
    public let rssKb: UInt64?
}

public struct ThreadBackgroundTerminalsListResult: Codable, Equatable, Sendable {
    public let data: [ThreadBackgroundTerminal]
    public let nextCursor: String?
}
