import Foundation

public struct OrchestrationTaskID: Codable, Equatable, Hashable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

public enum OrchestrationTaskSourceKind: String, Codable, Equatable, Sendable {
    case nativeGoal
    case explicitInstruction
}

public struct OrchestrationTaskSource: Codable, Equatable, Sendable {
    public let kind: OrchestrationTaskSourceKind
    public let reference: String
    public var revision: String?
    public var goal: String
    public var nativeGoalCreatedAt: Int64?

    public init(
        kind: OrchestrationTaskSourceKind,
        reference: String,
        revision: String? = nil,
        goal: String,
        nativeGoalCreatedAt: Int64? = nil,
    ) {
        self.kind = kind
        self.reference = reference
        self.revision = revision
        self.goal = goal
        self.nativeGoalCreatedAt = nativeGoalCreatedAt
    }
}

public enum OrchestrationTaskStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case working
    case waiting
    case decisionRequired
    case completed
    case unknown
}

public enum OrchestrationBlockerKind: String, Codable, Equatable, Sendable {
    case userDecision
    case access
    case runtime
    case externalDependency
    case unknown
}

public struct OrchestrationBlocker: Codable, Equatable, Sendable {
    public let kind: OrchestrationBlockerKind
    public var summary: String
    public var requiredDecision: String?
    public var observedAt: Date

    public init(
        kind: OrchestrationBlockerKind,
        summary: String,
        requiredDecision: String? = nil,
        observedAt: Date,
    ) {
        self.kind = kind
        self.summary = summary
        self.requiredDecision = requiredDecision
        self.observedAt = observedAt
    }
}

public struct OrchestrationEvidenceReference: Codable, Equatable, Sendable {
    public var reference: String
    public var summary: String?
    public var recordedAt: Date

    public init(reference: String, summary: String? = nil, recordedAt: Date) {
        self.reference = reference
        self.summary = summary
        self.recordedAt = recordedAt
    }
}

public struct OrchestrationTaskSnapshot: Codable, Equatable, Sendable {
    public var revision: Int
    public var status: OrchestrationTaskStatus
    public var completionCriteria: [String]
    public var currentStep: String?
    public var lastRelevantChange: String?
    public var blocker: OrchestrationBlocker?
    public var dependencies: [OrchestrationTaskID]
    public var evidence: [OrchestrationEvidenceReference]
    public var model: String?
    public var reasoningEffort: String?
    public var configuredProvider: String?
    public var subagents: OrchestrationSubagentCollection?
    public var capturedAt: Date
    public var isFresh: Bool
    /// When the coordinator first judged the open `decisionRequired`; later assessments that judge
    /// the same decision keep it (`OrchestrationTaskSnapshot.asksUser`).
    public var decisionRaisedAt: Date?
    /// When the user last wrote to the session themself, as its runtime last reported it.
    public var lastUserTurnAt: Date?
    /// When the coordinator last judged this task, with or without a finding.
    public var assessedAt: Date?
    /// The `revision` that judgement saw. Equal to `revision` means nothing changed since: no reason for
    /// another model turn and no full evidence in the next prompt. Nil for tasks judged before it existed.
    public var assessedRevision: Int?
    /// Last successful complexity review, including no-split. Excludes poll/turn timestamps.
    public var independentWorkReviewKey: String?
    /// Optional for older persisted tasks; maintained only from a bound native Goal read.
    public var goalStall: OrchestrationGoalStall?

    public init(
        revision: Int,
        status: OrchestrationTaskStatus = .unknown,
        completionCriteria: [String] = [],
        currentStep: String? = nil,
        lastRelevantChange: String? = nil,
        blocker: OrchestrationBlocker? = nil,
        dependencies: [OrchestrationTaskID] = [],
        evidence: [OrchestrationEvidenceReference] = [],
        model: String? = nil,
        reasoningEffort: String? = nil,
        configuredProvider: String? = nil,
        subagents: OrchestrationSubagentCollection? = nil,
        capturedAt: Date,
        isFresh: Bool = false,
        decisionRaisedAt: Date? = nil,
        lastUserTurnAt: Date? = nil,
        assessedAt: Date? = nil,
    ) {
        self.revision = revision
        self.status = status
        self.completionCriteria = completionCriteria
        self.currentStep = currentStep
        self.lastRelevantChange = lastRelevantChange
        self.blocker = blocker
        self.dependencies = dependencies
        self.evidence = evidence
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.configuredProvider = configuredProvider
        self.subagents = subagents
        self.capturedAt = capturedAt
        self.isFresh = isFresh
        self.decisionRaisedAt = decisionRaisedAt
        self.lastUserTurnAt = lastUserTurnAt
        self.assessedAt = assessedAt
    }
}

public struct OrchestrationTask: Codable, Equatable, Identifiable, Sendable {
    public let id: OrchestrationTaskID
    public var source: OrchestrationTaskSource
    public var instructionRevision: UUID?
    public var projectReferences: [String]
    public var responsibleSession: OrchestrationSessionIdentity?
    public var involvedSessions: [OrchestrationSessionIdentity]
    public var snapshot: OrchestrationTaskSnapshot
    public var modelStrategy: OrchestrationModelStrategy
    public var archivedAt: Date?
    public var workflow: WorkflowTaskMetadata?
    /// Set only by the reversible archive of a task whose session is gone.
    public var orphanArchive: OrchestrationOrphanArchive?
    /// Set when an unfinished task of a closed tile was handed to the project lead.
    public var handover: OrchestrationTaskHandover?

    public var isArchived: Bool {
        archivedAt != nil
    }

    /// Document-backed tasks declare their owner in the workflow link, not in the runtime snapshot.
    public var workflowOwner: OrchestrationSessionIdentity? {
        workflow?.linkedSession ?? responsibleSession
    }

    public init(
        id: OrchestrationTaskID = .init(),
        source: OrchestrationTaskSource,
        instructionRevision: UUID? = nil,
        projectReferences: [String] = [],
        responsibleSession: OrchestrationSessionIdentity? = nil,
        involvedSessions: [OrchestrationSessionIdentity] = [],
        snapshot: OrchestrationTaskSnapshot,
        modelStrategy: OrchestrationModelStrategy = .init(),
    ) {
        self.id = id
        self.source = source
        self.instructionRevision = instructionRevision
        self.projectReferences = projectReferences
        self.responsibleSession = responsibleSession
        self.involvedSessions = involvedSessions
        self.snapshot = snapshot
        self.modelStrategy = modelStrategy
    }
}
