import Foundation

public struct OrchestrationSubagentSnapshot: Codable, Equatable, Sendable {
    public let threadID: String
    public let status: String
    public let name: String?
    public let preview: String?
    public let model: String?
    public let reasoningEffort: String?
    /// Last native activity; missing in snapshots stored before it was captured.
    public let updatedAt: Date?
    public let nickname: String?
    public let role: String?

    public init(
        threadID: String, status: String, name: String?, preview: String?,
        model: String?, reasoningEffort: String?,
        updatedAt: Date? = nil, nickname: String? = nil, role: String? = nil,
    ) {
        self.threadID = threadID
        self.status = status
        self.name = name
        self.preview = preview
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.updatedAt = updatedAt
        self.nickname = nickname
        self.role = role
    }
}

/// Nil collection means that the native child catalog has not been verified.
public struct OrchestrationSubagentCollection: Codable, Equatable, Sendable {
    public let items: [OrchestrationSubagentSnapshot]
    public let hasMore: Bool

    public init(items: [OrchestrationSubagentSnapshot], hasMore: Bool) {
        self.items = items
        self.hasMore = hasMore
    }
}
