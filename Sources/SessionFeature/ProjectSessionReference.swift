import CodexAPI
import CoreDomain
import Foundation

public struct CodexThreadKey: Hashable, Sendable {
    public let accountID: AccountID
    public let threadID: String

    public init(accountID: AccountID, threadID: String) {
        self.accountID = accountID
        self.threadID = threadID
    }
}

public struct SessionPresentationMetadata: Equatable, Sendable {
    public let model: String?
    public let reasoning: String?
    public let permissions: SessionPermissionConfiguration
    public let memory: MemoryPackConfiguration

    public init(
        model: String?,
        reasoning: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
    ) {
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.memory = memory
    }
}

public enum SessionReachability: Equatable, Sendable {
    case available
    case workingDirectoryUnavailable
    case accountUnavailable
}

public struct ProjectSessionReference: Identifiable, Equatable, Sendable {
    public var id: CodexThreadKey {
        CodexThreadKey(accountID: account.id, threadID: threadID)
    }

    public let threadID: String
    public let sessionID: String
    public let forkedFromThreadID: String?
    public let parentThreadID: String?
    public let source: CodexThreadOrigin
    public let account: CodexAccountDescriptor
    public let title: String
    public let lastTask: String
    public let status: CodexSessionStatus
    public let model: String?
    public let modelProvider: String
    public let branch: String?
    public let workingDirectory: String
    public let updatedAt: Date
    public let archived: Bool
    public let reachability: SessionReachability
    public let reasoning: String?
    public let permissions: SessionPermissionConfiguration
    public let memory: MemoryPackConfiguration

    public init(
        threadID: String,
        account: CodexAccountDescriptor,
        title: String,
        lastTask: String,
        status: CodexSessionStatus,
        model: String?,
        modelProvider: String,
        branch: String?,
        workingDirectory: String,
        updatedAt: Date,
        archived: Bool,
        reachability: SessionReachability,
        reasoning: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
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
        self.account = account
        self.title = title
        self.lastTask = lastTask
        self.status = status
        self.model = model
        self.modelProvider = modelProvider
        self.branch = branch
        self.workingDirectory = workingDirectory
        self.updatedAt = updatedAt
        self.archived = archived
        self.reachability = reachability
        self.reasoning = reasoning
        self.permissions = permissions
        self.memory = memory
    }
}

public struct SessionCatalogFailure: Equatable, Sendable {
    public let account: CodexAccountDescriptor
    public let message: String

    public init(account: CodexAccountDescriptor, message: String) {
        self.account = account
        self.message = message
    }
}

public struct ProjectSessionCatalogSnapshot: Equatable, Sendable {
    public let sessions: [ProjectSessionReference]
    public let failures: [SessionCatalogFailure]
    public let loadedAt: Date
    public let usedCachedData: Bool
    public let sourceReferenceCount: Int

    public init(
        sessions: [ProjectSessionReference],
        failures: [SessionCatalogFailure],
        loadedAt: Date,
        usedCachedData: Bool,
        sourceReferenceCount: Int,
    ) {
        self.sessions = sessions
        self.failures = failures
        self.loadedAt = loadedAt
        self.usedCachedData = usedCachedData
        self.sourceReferenceCount = sourceReferenceCount
    }
}

public extension ProjectSessionReference {
    /// Present a native stored thread under its selected authentication account.
    func authenticated(as account: CodexAccountDescriptor) -> Self {
        .init(
            threadID: threadID, account: account, title: title, lastTask: lastTask, status: status,
            model: model, modelProvider: modelProvider, branch: branch, workingDirectory: workingDirectory,
            updatedAt: updatedAt, archived: archived, reachability: reachability, reasoning: reasoning,
            permissions: permissions, memory: memory, sessionID: sessionID,
            forkedFromThreadID: forkedFromThreadID, parentThreadID: parentThreadID, source: source,
        )
    }
}
