import CoreDomain
import Foundation

public enum CodexHomeKind: String, Codable, Equatable, Sendable {
    case isolated
    case existingLocal
}

/// Non-secret metadata for one Codex account profile.
public struct PersistedAccountProfile: Codable, Equatable, Sendable {
    public let id: AccountID
    public var alias: String
    public let createdAt: Date
    public var updatedAt: Date
    public var usageProvider: AccountUsageProvider?
    public var homeKind: CodexHomeKind
    public var workReservePercent: Int?

    public init(
        id: AccountID = AccountID(),
        alias: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        usageProvider: AccountUsageProvider? = nil,
        homeKind: CodexHomeKind = .isolated,
        workReservePercent: Int? = nil,
    ) {
        self.id = id
        self.alias = alias
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.usageProvider = usageProvider
        self.homeKind = homeKind
        self.workReservePercent = workReservePercent
    }
}
