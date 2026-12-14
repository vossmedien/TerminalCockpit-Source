import CoreDomain
import Foundation

/// Identity is an occurrence, never just a message's wording or its reader.
public struct InboxEvent: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case question, decision, result, schedule, mail, recovery, failure, summary
    }

    public enum Status: String, Codable, CaseIterable, Sendable {
        case informational, waiting, working, resolved, superseded, failed, unknown
    }

    public let id: String
    public var kind: Kind
    public var status: Status
    public var title: String
    public var body: String
    public var source: InboxSource
    public let createdAt: Date
    public var updatedAt: Date
    public var revision: Int

    public init(
        id: String, kind: Kind, status: Status, title: String, body: String,
        source: InboxSource, createdAt: Date = Date(), updatedAt: Date? = nil, revision: Int = 0,
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.title = title
        self.body = body
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.revision = revision
    }

    public var needsDecision: Bool {
        status == .waiting
    }

    public var isOpen: Bool {
        [.waiting, .working, .unknown].contains(status)
    }
}

public struct InboxSource: Codable, Equatable, Sendable {
    public var label: String
    public var projectID: ProjectID?
    public var sessionID: SessionID?
    public var accountID: AccountID?
    public var threadID: String?
    public var questionID: String?
    public var dialogKey: String?
    public var scheduleID: UUID?
    public var runID: String?
    public var workPackageID: OrchestrationWorkPackageID?
    public var mailReference: String?

    public init(
        label: String, projectID: ProjectID? = nil, sessionID: SessionID? = nil,
        accountID: AccountID? = nil, threadID: String? = nil, questionID: String? = nil,
        dialogKey: String? = nil, scheduleID: UUID? = nil, runID: String? = nil,
        workPackageID: OrchestrationWorkPackageID? = nil, mailReference: String? = nil,
    ) {
        self.label = label
        self.projectID = projectID
        self.sessionID = sessionID
        self.accountID = accountID
        self.threadID = threadID
        self.questionID = questionID
        self.dialogKey = dialogKey
        self.scheduleID = scheduleID
        self.runID = runID
        self.workPackageID = workPackageID
        self.mailReference = mailReference
    }
}
