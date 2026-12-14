import CoreDomain
import Foundation

public struct CodexAccountDescriptor: Equatable, Hashable, Sendable {
    public let id: AccountID
    public let name: String

    public init(id: AccountID, name: String) {
        self.id = id
        self.name = name
    }
}

public enum CodexSessionStatus: String, Codable, Equatable, Sendable {
    case active
    case waitingOnApproval
    case waitingOnUserInput
    case idle
    case notLoaded
    case systemError
    case unknown
}

public enum CodexThreadOrigin: Equatable, Sendable {
    public enum SubAgentKind: Equatable, Sendable {
        case review
        case compact
        case memoryConsolidation
        case threadSpawn
        case other(String)
        case unknown
    }

    case cli
    case vscode
    case exec
    case appServer
    case custom(String)
    case subAgent(SubAgentKind)
    case unknown
}

public struct CodexSessionRecord: Equatable, Sendable {
    public let threadID: String
    public let sessionID: String
    public let forkedFromThreadID: String?
    public let parentThreadID: String?
    public let source: CodexThreadOrigin
    public let workingDirectory: String
    public let name: String?
    public let preview: String
    public let status: CodexSessionStatus
    public let modelProvider: String
    public let model: String?
    public let reasoningEffort: String?
    public let branch: String?
    public let createdAt: Date
    public let updatedAt: Date
    public let archived: Bool

    public init(
        threadID: String,
        workingDirectory: String,
        name: String? = nil,
        preview: String,
        status: CodexSessionStatus,
        modelProvider: String,
        model: String? = nil,
        reasoningEffort: String? = nil,
        branch: String? = nil,
        createdAt: Date,
        updatedAt: Date,
        archived: Bool,
        sessionID: String? = nil,
        forkedFromThreadID: String? = nil,
        parentThreadID: String? = nil,
        source: CodexThreadOrigin = .unknown,
    ) {
        self.threadID = threadID
        self.sessionID = sessionID ?? threadID
        self.forkedFromThreadID = forkedFromThreadID
        self.parentThreadID = parentThreadID
        self.source = source
        self.workingDirectory = workingDirectory
        self.name = name
        self.preview = preview
        self.status = status
        self.modelProvider = modelProvider
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.branch = branch
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.archived = archived
    }
}

public struct CodexSessionPage: Equatable, Sendable {
    public let sessions: [CodexSessionRecord]
    public let nextCursor: String?

    public init(sessions: [CodexSessionRecord], nextCursor: String?) {
        self.sessions = sessions
        self.nextCursor = nextCursor
    }
}

public protocol CodexSessionSource: Sendable {
    var account: CodexAccountDescriptor { get }

    func listSessions(cursor: String?, archived: Bool, limit: Int) async throws -> CodexSessionPage
}
