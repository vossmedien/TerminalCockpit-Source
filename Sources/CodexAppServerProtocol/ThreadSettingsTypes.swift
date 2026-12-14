/// `serviceTier` is sent only when set: a tier ("priority" is Codex's Fast mode) or an explicit
/// null, which clears it back to the standard tier. Omitted, the thread keeps its tier.
public struct ThreadSettingsUpdateParams: Codable, Equatable, Sendable {
    public enum ServiceTierChange: Equatable, Sendable {
        case set(String)
        case clear
    }

    public let threadId: String
    public let model: String?
    public let effort: String?
    public let serviceTier: ServiceTierChange?
    public let approvalPolicy: JSONValue?
    public let sandboxPolicy: JSONValue?

    public init(
        threadId: String, model: String? = nil, effort: String? = nil, serviceTier: ServiceTierChange? = nil,
        approvalPolicy: JSONValue? = nil, sandboxPolicy: JSONValue? = nil,
    ) {
        self.threadId = threadId
        self.model = model
        self.effort = effort
        self.serviceTier = serviceTier
        self.approvalPolicy = approvalPolicy
        self.sandboxPolicy = sandboxPolicy
    }

    private enum CodingKeys: String, CodingKey {
        case threadId, model, effort, serviceTier, approvalPolicy, sandboxPolicy
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        threadId = try container.decode(String.self, forKey: .threadId)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
        approvalPolicy = try container.decodeIfPresent(JSONValue.self, forKey: .approvalPolicy)
        sandboxPolicy = try container.decodeIfPresent(JSONValue.self, forKey: .sandboxPolicy)
        if container.contains(.serviceTier) {
            serviceTier = try container.decodeNil(forKey: .serviceTier)
                ? .clear : .set(container.decode(String.self, forKey: .serviceTier))
        } else {
            serviceTier = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(threadId, forKey: .threadId)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(effort, forKey: .effort)
        try container.encodeIfPresent(approvalPolicy, forKey: .approvalPolicy)
        try container.encodeIfPresent(sandboxPolicy, forKey: .sandboxPolicy)
        switch serviceTier {
        case let .set(tier): try container.encode(tier, forKey: .serviceTier)
        case .clear: try container.encodeNil(forKey: .serviceTier)
        case nil: break
        }
    }
}

public struct ThreadSettingsUpdatedNotification: Codable, Equatable, Sendable {
    public let threadId: String
    public let threadSettings: ThreadSettings

    public init(threadId: String, threadSettings: ThreadSettings) {
        self.threadId = threadId
        self.threadSettings = threadSettings
    }
}

public struct ThreadSettings: Codable, Equatable, Sendable {
    public let model: String
    public let effort: String?
    /// "priority" while Codex runs in Fast mode; nil or another tier otherwise.
    public var serviceTier: String?
    public let approvalPolicy: JSONValue?
    public let sandboxPolicy: JSONValue?

    public init(
        model: String, effort: String?, serviceTier: String? = nil,
        approvalPolicy: JSONValue? = nil, sandboxPolicy: JSONValue? = nil,
    ) {
        self.model = model
        self.effort = effort
        self.serviceTier = serviceTier
        self.approvalPolicy = approvalPolicy
        self.sandboxPolicy = sandboxPolicy
    }
}
