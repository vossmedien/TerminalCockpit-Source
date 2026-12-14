import CoreDomain
import Foundation

public struct PersistedSessionReference: Codable, Equatable, Sendable {
    public let id: SessionID
    public let projectID: ProjectID
    public let accountID: AccountID
    public var historyAccountID: AccountID?
    public var threadID: String?
    public var name: String
    public var model: String?
    public var reasoning: String?
    public var permissions: SessionPermissionConfiguration
    public var memory: MemoryPackConfiguration
    public var computerUsePolicy: ComputerUseSessionPolicy
    public var workingDirectory: String?
    /// Match the Unix Double stored by SQLite so exact CAS also holds before the first reload.
    public var updatedAt: Date {
        didSet { updatedAt = Date(timeIntervalSince1970: updatedAt.timeIntervalSince1970) }
    }

    /// The native conversation's last activity, separate from the app record's `updatedAt`.
    public var lastActivityAt: Date?

    public var handoffOrigin: PersistedHandoffOrigin?

    public var effectiveHistoryAccountID: AccountID {
        historyAccountID ?? accountID
    }

    public init(
        id: SessionID,
        projectID: ProjectID,
        accountID: AccountID,
        historyAccountID: AccountID? = nil,
        threadID: String? = nil,
        name: String,
        model: String? = nil,
        reasoning: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
        computerUsePolicy: ComputerUseSessionPolicy = .off,
        workingDirectory: String? = nil,
        updatedAt: Date,
        lastActivityAt: Date? = nil,
        handoffOrigin: PersistedHandoffOrigin? = nil,
    ) {
        self.id = id
        self.projectID = projectID
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.threadID = threadID
        self.name = name
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.memory = memory
        self.computerUsePolicy = computerUsePolicy
        self.workingDirectory = workingDirectory
        self.updatedAt = Date(timeIntervalSince1970: updatedAt.timeIntervalSince1970)
        self.lastActivityAt = lastActivityAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970) }
        self.handoffOrigin = handoffOrigin
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectID, accountID, historyAccountID, threadID, name, model, reasoning
        case permissions, memory, computerUsePolicy, workingDirectory, updatedAt, lastActivityAt, handoffOrigin
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: values.decode(SessionID.self, forKey: .id),
            projectID: values.decode(ProjectID.self, forKey: .projectID),
            accountID: values.decode(AccountID.self, forKey: .accountID),
            historyAccountID: values.decodeIfPresent(AccountID.self, forKey: .historyAccountID),
            threadID: values.decodeIfPresent(String.self, forKey: .threadID),
            name: values.decode(String.self, forKey: .name),
            model: values.decodeIfPresent(String.self, forKey: .model),
            reasoning: values.decodeIfPresent(String.self, forKey: .reasoning),
            permissions: values.decode(SessionPermissionConfiguration.self, forKey: .permissions),
            memory: values.decode(MemoryPackConfiguration.self, forKey: .memory),
            computerUsePolicy: values.decode(ComputerUseSessionPolicy.self, forKey: .computerUsePolicy),
            workingDirectory: values.decodeIfPresent(String.self, forKey: .workingDirectory),
            updatedAt: values.decode(Date.self, forKey: .updatedAt),
            lastActivityAt: values.decodeIfPresent(Date.self, forKey: .lastActivityAt),
            handoffOrigin: values.decodeIfPresent(PersistedHandoffOrigin.self, forKey: .handoffOrigin),
        )
    }
}

public struct PersistedHandoffOrigin: Codable, Equatable, Sendable {
    public let threadID: String
    public let accountID: AccountID
    public let sessionName: String
    public let accountName: String

    public init(threadID: String, accountID: AccountID, sessionName: String, accountName: String) {
        self.threadID = threadID
        self.accountID = accountID
        self.sessionName = sessionName
        self.accountName = accountName
    }
}
