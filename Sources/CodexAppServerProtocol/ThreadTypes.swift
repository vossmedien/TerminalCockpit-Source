public struct ThreadRecord: Codable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let forkedFromId: String?
    public let parentThreadId: String?
    public let preview: String
    public let cwd: String
    public let name: String?
    public let status: JSONValue
    public let turns: [JSONValue]
    public let source: JSONValue
    public let cliVersion: String
    public let createdAt: Int64
    public let updatedAt: Int64
    public let recencyAt: Int64?
    public let modelProvider: String
    public let model: String?
    public let reasoningEffort: String?
    public let gitInfo: ThreadGitInfo?
    public let ephemeral: Bool
    /// Rollout file of the thread inside its Codex home, when the server reports it.
    public let path: String?
    public let agentNickname: String?
    public let agentRole: String?

    public init(
        id: String,
        sessionId: String,
        forkedFromId: String? = nil,
        parentThreadId: String? = nil,
        preview: String,
        cwd: String,
        name: String?,
        status: JSONValue,
        turns: [JSONValue] = [],
        source: JSONValue = .string("unknown"),
        cliVersion: String = "",
        createdAt: Int64,
        updatedAt: Int64,
        recencyAt: Int64? = nil,
        modelProvider: String,
        gitInfo: ThreadGitInfo? = nil,
        ephemeral: Bool = false,
        model: String? = nil,
        reasoningEffort: String? = nil,
        path: String? = nil,
        agentNickname: String? = nil,
        agentRole: String? = nil,
    ) {
        self.id = id
        self.sessionId = sessionId
        self.forkedFromId = forkedFromId
        self.parentThreadId = parentThreadId
        self.preview = preview
        self.cwd = cwd
        self.name = name
        self.status = status
        self.turns = turns
        self.source = source
        self.cliVersion = cliVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.recencyAt = recencyAt
        self.modelProvider = modelProvider
        self.gitInfo = gitInfo
        self.ephemeral = ephemeral
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.path = path
        self.agentNickname = agentNickname
        self.agentRole = agentRole
    }
}

public struct ThreadGitInfo: Codable, Equatable, Sendable {
    public let branch: String?
    public let originUrl: String?
    public let sha: String?

    public init(branch: String? = nil, originUrl: String? = nil, sha: String? = nil) {
        self.branch = branch
        self.originUrl = originUrl
        self.sha = sha
    }
}

public struct ThreadListParams: Codable, Equatable, Sendable {
    public static let allSourceKinds = [
        "cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
        "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown",
    ]

    public let cursor: String?
    public let limit: Int?
    public let parentThreadId: String?
    public let ancestorThreadId: String?
    public let sourceKinds: [String]?
    public let cwd: String?
    public let archived: Bool?
    public let modelProviders: [String]?
    public let useStateDbOnly: Bool
    public let searchTerm: String?
    public let sortDirection: String?
    public let sortKey: String?

    public init(
        cursor: String? = nil,
        limit: Int? = nil,
        parentThreadId: String? = nil,
        ancestorThreadId: String? = nil,
        sourceKinds: [String]? = nil,
        cwd: String? = nil,
        archived: Bool? = nil,
        modelProviders: [String]? = nil,
        useStateDbOnly: Bool = false,
        searchTerm: String? = nil,
        sortDirection: String? = nil,
        sortKey: String? = nil,
    ) {
        self.cursor = cursor
        self.limit = limit
        self.parentThreadId = parentThreadId
        self.ancestorThreadId = ancestorThreadId
        self.sourceKinds = sourceKinds
        self.cwd = cwd
        self.archived = archived
        self.modelProviders = modelProviders
        self.useStateDbOnly = useStateDbOnly
        self.searchTerm = searchTerm
        self.sortDirection = sortDirection
        self.sortKey = sortKey
    }
}

public struct ThreadListResult: Codable, Equatable, Sendable {
    public let data: [ThreadRecord]
    public let nextCursor: String?
    public let backwardsCursor: String?
}

public struct ThreadReadParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let includeTurns: Bool

    public init(threadId: String, includeTurns: Bool = false) {
        self.threadId = threadId
        self.includeTurns = includeTurns
    }
}

public struct ThreadReadResult: Codable, Equatable, Sendable {
    public let thread: ThreadRecord
}

public struct ThreadResumeParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let model: String?
    public let cwd: String?
    public let excludeTurns: Bool?
    public let initialTurnsPage: ThreadResumeInitialTurnsPageParams?
    public let approvalPolicy: String?
    public let sandbox: String?
    public let developerInstructions: String?
    public let config: [String: JSONValue]?

    public init(
        threadId: String,
        model: String? = nil,
        cwd: String? = nil,
        excludeTurns: Bool? = nil,
        initialTurnsPage: ThreadResumeInitialTurnsPageParams? = nil,
        approvalPolicy: String? = nil,
        sandbox: String? = nil,
        developerInstructions: String? = nil,
        config: [String: JSONValue]? = nil,
    ) {
        self.threadId = threadId
        self.model = model
        self.cwd = cwd
        self.excludeTurns = excludeTurns
        self.initialTurnsPage = initialTurnsPage
        self.approvalPolicy = approvalPolicy
        self.sandbox = sandbox
        self.developerInstructions = developerInstructions
        self.config = config
    }
}

public struct ThreadResumeInitialTurnsPageParams: Codable, Equatable, Sendable {
    public let limit: Int?
    public let sortDirection: ThreadTurnsSortDirection?
    public let itemsView: ThreadTurnItemsView?

    public init(
        limit: Int? = nil,
        sortDirection: ThreadTurnsSortDirection? = nil,
        itemsView: ThreadTurnItemsView? = nil,
    ) {
        self.limit = limit.map { min(max($0, 1), ThreadTurnsListParams.maximumPageSize) }
        self.sortDirection = sortDirection
        self.itemsView = itemsView
    }
}

public struct ThreadOperationResult: Codable, Equatable, Sendable {
    public let thread: ThreadRecord
    public let model: String
    public let modelProvider: String
    public let serviceTier: String?
    public let cwd: String
    public let instructionSources: [String]
    public let initialTurnsPage: ThreadTurnsListResult?
    public let turnsBackwardsCursor: String?
    public let reasoningEffort: String?
    public let approvalPolicy: JSONValue?
    public let sandbox: JSONValue?
    public let activePermissionProfile: ThreadActivePermissionProfile?
}

public struct ThreadActivePermissionProfile: Codable, Equatable, Sendable {
    public let id: String
    public let extends: String?
}

public struct ThreadInjectItemsParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let items: [JSONValue]

    public init(threadId: String, items: [JSONValue]) {
        self.threadId = threadId
        self.items = items
    }
}

public struct ThreadSetNameParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let name: String

    public init(threadId: String, name: String) {
        self.threadId = threadId
        self.name = name
    }
}

public struct ThreadForkParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let cwd: String?
    public let model: String?

    public init(threadId: String, cwd: String? = nil, model: String? = nil) {
        self.threadId = threadId
        self.cwd = cwd
        self.model = model
    }
}

public struct ThreadArchiveParams: Codable, Equatable, Sendable {
    public let threadId: String

    public init(threadId: String) {
        self.threadId = threadId
    }
}
