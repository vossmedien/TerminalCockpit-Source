import Foundation

/// Workflow orders are separate from a session's native step checklist. Status is descriptive,
/// never permission or proof of acceptance. Plain strings keep future source/status values readable.
public struct CompanionWorkflowTask: Codable, Equatable, Sendable {
    public struct Owner: Codable, Equatable, Sendable {
        public let projectID: UUID
        public let sessionID: UUID
        public let accountID: UUID
        public let threadID: String?
        public let runtimeIdentifier: String

        public init(
            projectID: UUID, sessionID: UUID, accountID: UUID, threadID: String?, runtimeIdentifier: String,
        ) {
            self.projectID = projectID
            self.sessionID = sessionID
            self.accountID = accountID
            self.threadID = threadID
            self.runtimeIdentifier = runtimeIdentifier
        }
    }

    /// Optional for descriptive entries that have no actionable Mac task identity.
    public let taskID: UUID?
    public let contractRevision: String
    public let sourceRevision: String?
    public let sourceKind: String
    public let provenance: String
    public let title: String
    public let status: String
    public let observedAt: Date
    public var sourceReference: String?
    public var nativeGoalCreatedAt: Int64?
    public var nativeGoalStatus: String?
    public var projectID: UUID?
    public var projectReferences: [String]?
    public var owner: Owner?
    public var nextAction: String?
    public var archivedAt: Date?
    public var criteriaCount: Int?
    public var passedCriteriaCount: Int?
    public var packageCount: Int?
    /// A fresh original binding is required independently of workflow/source revisions.
    public var binding: CompanionSessionBinding?

    public init(
        taskID: UUID? = nil, contractRevision: String, sourceRevision: String?, sourceKind: String,
        provenance: String, title: String, status: String, observedAt: Date,
    ) {
        self.taskID = taskID
        self.contractRevision = contractRevision
        self.sourceRevision = sourceRevision
        self.sourceKind = sourceKind
        self.provenance = provenance
        self.title = title
        self.status = status
        self.observedAt = observedAt
    }
}

/// Explicit projection archive request. This never completes, deletes or changes a native Goal.
public struct CompanionWorkflowTaskArchiveMutation: Codable, Equatable, Sendable {
    public let taskID: UUID
    public let expectedContractRevision: String
    public let expectedSourceRevision: String?
    public let reason: String

    public init(
        taskID: UUID, expectedContractRevision: String, expectedSourceRevision: String?, reason: String,
    ) {
        self.taskID = taskID
        self.expectedContractRevision = expectedContractRevision
        self.expectedSourceRevision = expectedSourceRevision
        self.reason = reason
    }

    public var isValid: Bool {
        CompanionSessionBinding.validText(expectedContractRevision, maximum: 512)
            && expectedSourceRevision.map { CompanionSessionBinding.validText($0, maximum: 512) } != false
            && !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && reason.count <= 1000
    }
}
