import CoreDomain
import Foundation

public enum ScheduledTarget: Codable, Equatable, Sendable {
    case session(ScheduledSessionTarget)
    case project(ProjectID)
    case orchestrator(projectID: ProjectID?)
}

public struct ScheduledSessionTarget: Codable, Equatable, Sendable {
    public let sessionID: SessionID
    public let projectID: ProjectID
    public let accountID: AccountID
    public let provider: String
    public let threadID: String?

    public init(
        sessionID: SessionID, projectID: ProjectID, accountID: AccountID,
        provider: String, threadID: String?,
    ) {
        self.sessionID = sessionID
        self.projectID = projectID
        self.accountID = accountID
        self.provider = provider
        self.threadID = threadID
    }
}

public struct ScheduledExecutionChoice: Codable, Equatable, Sendable {
    public var accountID: AccountID?
    public var provider: String?
    public var model: String?
    public var reasoningEffort: String?

    public init(
        accountID: AccountID? = nil, provider: String? = nil,
        model: String? = nil, reasoningEffort: String? = nil,
    ) {
        self.accountID = accountID
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

/// A record of the user's specific intent, never authority taken from a mail or worker response.
public struct ScheduledAuthority: Codable, Equatable, Sendable {
    public enum Origin: String, Codable, Sendable {
        case editor, directChat, sessionMention, companion
    }

    public let requestID: UUID
    public let origin: Origin
    public let instruction: String
    public let createdAt: Date
    /// SHA-256 of the complete agreed content at the moment this authority was granted. `nil` in
    /// records written before the CHANGED state; those still compare their instruction text.
    public let contentDigest: String?

    public init(
        requestID: UUID = UUID(), origin: Origin, instruction: String, createdAt: Date = Date(),
        contentDigest: String? = nil,
    ) {
        self.requestID = requestID
        self.origin = origin
        self.instruction = instruction
        self.createdAt = createdAt
        self.contentDigest = contentDigest
    }
}
