import Foundation

public struct OrchestrationWorkPackageID: Codable, Equatable, Hashable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// Fachliche Abnahme; ein nativer Threadstatus ist davon unabhängig.
public enum OrchestrationWorkPackageStatus: String, Codable, CaseIterable, Sendable {
    case planned
    case working
    case waiting
    case blocked
    case resultSubmitted
    case integrated
    case verified
    case failed
    case cancelled
    case unknown
}

public struct OrchestrationWorkPackageExecution: Codable, Equatable, Sendable {
    public let accountID: AccountID
    public let parentThreadID: String
    public let threadID: String
    public let linkedAt: Date
    public var nativeStatus: String?
    public var model: String?
    public var reasoningEffort: String?
    public var observedAt: Date?
    public var isFresh: Bool

    public init(
        accountID: AccountID, parentThreadID: String, threadID: String, linkedAt: Date,
        nativeStatus: String? = nil, model: String? = nil, reasoningEffort: String? = nil,
        observedAt: Date? = nil, isFresh: Bool = false,
    ) {
        self.accountID = accountID
        self.parentThreadID = parentThreadID
        self.threadID = threadID
        self.linkedAt = linkedAt
        self.nativeStatus = nativeStatus
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.observedAt = observedAt
        self.isFresh = isFresh
    }
}

/// A review package is read-only and must be owned by a session other than the builder.
public enum OrchestrationWorkPackageKind: String, Codable, Sendable {
    case implementation
    case review
}

public struct OrchestrationWorkPackage: Codable, Equatable, Identifiable, Sendable {
    public let id: OrchestrationWorkPackageID
    public let parentTaskID: OrchestrationTaskID
    public var owner: OrchestrationSessionIdentity
    public var title: String
    public var sourceReferences: [String]
    public var writeBoundaries: [String]
    public var dependencies: [OrchestrationWorkPackageID]
    public var acceptanceCriteria: [String]
    public var expectedReturn: String
    public var status: OrchestrationWorkPackageStatus
    public var statusReason: String?
    public var evidence: [OrchestrationEvidenceReference]
    /// Persisted with the existing package; native output is independent from business validation.
    public var resultPackage: WorkResultPackage?
    /// Nil keeps every stored package an implementation package.
    public var kind: OrchestrationWorkPackageKind?
    public var reviewStage: WorkflowStage?
    public var reviewCandidate: String?
    /// The parent contract revision the reviewer actually received.
    public var reviewContractRevision: String?
    public var modelStrategy: OrchestrationModelStrategy
    public var executions: [OrchestrationWorkPackageExecution]
    public var activeExecutionThreadID: String?
    public var revision: Int
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: OrchestrationWorkPackageID = .init(),
        parentTaskID: OrchestrationTaskID, owner: OrchestrationSessionIdentity,
        title: String, sourceReferences: [String] = [], writeBoundaries: [String] = [],
        dependencies: [OrchestrationWorkPackageID] = [], acceptanceCriteria: [String] = [],
        expectedReturn: String, status: OrchestrationWorkPackageStatus = .planned,
        statusReason: String? = nil, evidence: [OrchestrationEvidenceReference] = [],
        resultPackage: WorkResultPackage? = nil,
        kind: OrchestrationWorkPackageKind? = nil, reviewStage: WorkflowStage? = nil,
        reviewCandidate: String? = nil, reviewContractRevision: String? = nil,
        modelStrategy: OrchestrationModelStrategy = .init(),
        executions: [OrchestrationWorkPackageExecution] = [], activeExecutionThreadID: String? = nil,
        revision: Int = 0, createdAt: Date = Date(), updatedAt: Date = Date(),
    ) {
        self.id = id
        self.parentTaskID = parentTaskID
        self.owner = owner
        self.title = title
        self.sourceReferences = sourceReferences
        self.writeBoundaries = writeBoundaries
        self.dependencies = dependencies
        self.acceptanceCriteria = acceptanceCriteria
        self.expectedReturn = expectedReturn
        self.status = status
        self.statusReason = statusReason
        self.evidence = evidence
        self.resultPackage = resultPackage
        self.kind = kind
        self.reviewStage = reviewStage
        self.reviewCandidate = reviewCandidate
        self.reviewContractRevision = reviewContractRevision
        self.modelStrategy = modelStrategy
        self.executions = executions
        self.activeExecutionThreadID = activeExecutionThreadID
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

extension OrchestrationWorkPackage {
    /// Review packages are read-only and always owned by a session other than the builder.
    func ownerIsValid(for task: OrchestrationTask) -> Bool {
        guard kind == .review else { return task.responsibleSession == owner }
        guard let builder = task.workflowOwner, builder != owner,
              writeBoundaries.isEmpty,
              reviewStage == .codeReview || reviewStage == .security,
              let candidate = reviewCandidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty
        else { return false }
        return true
    }
}
