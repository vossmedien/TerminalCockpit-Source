import CoreDomain
import Foundation

public struct PersistedWorkspace: Codable, Equatable, Sendable {
    public var projects: [PersistedProject]
    public var sessions: [PersistedSessionReference]
    public var tiles: [PersistedWorkspaceTile]
    public var windows: [PersistedWindowLayout]

    public init(
        projects: [PersistedProject] = [],
        sessions: [PersistedSessionReference] = [],
        tiles: [PersistedWorkspaceTile] = [],
        windows: [PersistedWindowLayout] = [],
    ) {
        self.projects = projects
        self.sessions = sessions
        self.tiles = tiles
        self.windows = windows
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projects = try container.decodeIfPresent([PersistedProject].self, forKey: .projects) ?? []
        sessions = try container.decodeIfPresent([PersistedSessionReference].self, forKey: .sessions) ?? []
        tiles = try container.decodeIfPresent([PersistedWorkspaceTile].self, forKey: .tiles) ?? []
        windows = try container.decodeIfPresent([PersistedWindowLayout].self, forKey: .windows) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case projects
        case sessions
        case tiles
        case windows
    }
}

public struct PersistedProject: Codable, Equatable, Identifiable, Sendable {
    public let id: ProjectID
    public var name: String
    public var canonicalPath: String
    public var groupName: String?
    public var sortOrder: Int
    public var lastOpenedAt: Date?
    public var defaultPermissions: SessionPermissionConfiguration
    public var computerUseAllowlist: ComputerUseProjectAllowlist
    /// A folder of the user's, or the app's own container of project-independent chats (ADR 0026).
    public var kind: ProjectKind

    public init(
        id: ProjectID,
        name: String,
        canonicalPath: String,
        groupName: String? = nil,
        sortOrder: Int = 0,
        lastOpenedAt: Date? = nil,
        defaultPermissions: SessionPermissionConfiguration = .safeDefault,
        computerUseAllowlist: ComputerUseProjectAllowlist = .empty,
        kind: ProjectKind = .project,
    ) {
        self.id = id
        self.name = name
        self.canonicalPath = canonicalPath
        self.groupName = groupName
        self.sortOrder = sortOrder
        self.lastOpenedAt = lastOpenedAt
        self.defaultPermissions = defaultPermissions
        self.computerUseAllowlist = computerUseAllowlist
        self.kind = kind
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ProjectID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        canonicalPath = try container.decode(String.self, forKey: .canonicalPath)
        groupName = try container.decodeIfPresent(String.self, forKey: .groupName)
        sortOrder = try container.decode(Int.self, forKey: .sortOrder)
        lastOpenedAt = try container.decodeIfPresent(Date.self, forKey: .lastOpenedAt)
        defaultPermissions = try container.decode(SessionPermissionConfiguration.self, forKey: .defaultPermissions)
        computerUseAllowlist = try container.decode(ComputerUseProjectAllowlist.self, forKey: .computerUseAllowlist)
        // Saved before chats existed: every project was the user's.
        kind = try container.decodeIfPresent(ProjectKind.self, forKey: .kind) ?? .project
    }
}

/// What a project row stands for; older rows and older builds only know `.project`.
public enum ProjectKind: String, Codable, Equatable, Sendable {
    /// A folder the user registered.
    case project
    /// The hidden container of the chats that belong to no project, in the app's own data.
    case chats
}
