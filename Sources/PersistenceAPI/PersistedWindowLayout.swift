import CoreDomain
import Foundation

public enum PersistedSidebarMode: String, Codable, Sendable {
    case expanded
    case compact
    case hidden
}

public struct PersistedWindowLayout: Codable, Equatable, Sendable {
    public let id: UUID
    public var sidebarMode: PersistedSidebarMode
    public var selectedProjectID: ProjectID?
    public var focusedSessionID: SessionID?
    public var originX: Double
    public var originY: Double
    public var width: Double
    public var height: Double
    public var sessionTileLayouts: [PersistedSessionTileLayout]

    public init(
        id: UUID,
        sidebarMode: PersistedSidebarMode,
        selectedProjectID: ProjectID? = nil,
        focusedSessionID: SessionID? = nil,
        originX: Double,
        originY: Double,
        width: Double,
        height: Double,
        sessionTileLayouts: [PersistedSessionTileLayout] = [],
    ) {
        self.id = id
        self.sidebarMode = sidebarMode
        self.selectedProjectID = selectedProjectID
        self.focusedSessionID = focusedSessionID
        self.originX = originX
        self.originY = originY
        self.width = width
        self.height = height
        self.sessionTileLayouts = sessionTileLayouts
    }
}
