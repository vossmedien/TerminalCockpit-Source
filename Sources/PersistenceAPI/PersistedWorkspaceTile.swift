import CoreDomain
import Foundation

public enum PersistedWorkspaceTileVisibility: String, Codable, Equatable, Sendable {
    case visible
    case closed
}

public struct PersistedWorkspaceTile: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let projectID: ProjectID
    public var sessionID: SessionID?
    public var visibility: PersistedWorkspaceTileVisibility
    public var sortOrder: Int
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        projectID: ProjectID,
        sessionID: SessionID?,
        visibility: PersistedWorkspaceTileVisibility = .visible,
        sortOrder: Int = 0,
        updatedAt: Date = Date(),
    ) {
        self.id = id
        self.projectID = projectID
        self.sessionID = sessionID
        self.visibility = visibility
        self.sortOrder = sortOrder
        self.updatedAt = updatedAt
    }
}
