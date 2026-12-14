public struct ModelDescriptor: Codable, Equatable, Sendable {
    public let id: String
    public let model: String
    public let displayName: String
    public let description: String
    public let hidden: Bool
    public let isDefault: Bool
    public let defaultReasoningEffort: String
    public let supportedReasoningEfforts: [ReasoningEffortOption]
    public let availabilityNux: ModelAvailabilityNux?
    public let upgrade: String?
    public let upgradeInfo: ModelUpgradeInfo?
    public let serviceTiers: [ModelServiceTier]?
    public let defaultServiceTier: String?
    public let inputModalities: [String]?
    public let supportsPersonality: Bool?
}

public struct ReasoningEffortOption: Codable, Equatable, Sendable {
    public let reasoningEffort: String
    public let description: String
}

public struct ModelAvailabilityNux: Codable, Equatable, Sendable {
    public let message: String
}

public struct ModelUpgradeInfo: Codable, Equatable, Sendable {
    public let model: String
    public let migrationMarkdown: String?
    public let modelLink: String?
    public let upgradeCopy: String?
}

public struct ModelServiceTier: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let description: String
}

public struct ModelListParams: Codable, Equatable, Sendable {
    public let cursor: String?
    public let limit: Int?
    public let includeHidden: Bool?

    public init(cursor: String? = nil, limit: Int? = nil, includeHidden: Bool? = nil) {
        self.cursor = cursor
        self.limit = limit
        self.includeHidden = includeHidden
    }
}

public struct ModelListResult: Codable, Equatable, Sendable {
    public let data: [ModelDescriptor]
    public let nextCursor: String?
}
