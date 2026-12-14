import Foundation

/// Optional metadata in the existing orchestration payload. Definitions remain in their source document.
public struct WorkflowTaskMetadata: Codable, Equatable, Sendable {
    public var document: WorkflowDocumentSource?
    public var kind: WorkflowWorkKind
    public var criteria: [WorkflowCriterion]
    public var assessments: [WorkflowCriterionAssessment]
    public var evidence: [WorkflowStageEvidence]
    /// A document assignment is a navigation link, never authority to select or dispatch a runtime.
    public var requestedSessionID: SessionID?
    public var linkedSession: OrchestrationSessionIdentity?
    public var linkedGoalCreatedAt: Int64?
    public var decision: String?
    public var reportedStatus: WorkflowReportedStatus?
    /// Nil keeps an unclassified legacy contract; it is never silently guessed from prose.
    public var risk: WorkflowRiskClass?
    public var securityRelevant: Bool?
    public var visibleChange: Bool?
    public var acceptance: WorkflowAcceptance?

    public var isSecurityRelevant: Bool {
        securityRelevant ?? false
    }

    public var isVisibleChange: Bool {
        visibleChange ?? false
    }

    public init(
        document: WorkflowDocumentSource? = nil, kind: WorkflowWorkKind = .code,
        criteria: [WorkflowCriterion] = [], assessments: [WorkflowCriterionAssessment] = [],
        evidence: [WorkflowStageEvidence] = [], requestedSessionID: SessionID? = nil,
        linkedSession: OrchestrationSessionIdentity? = nil,
        linkedGoalCreatedAt: Int64? = nil, decision: String? = nil, reportedStatus: WorkflowReportedStatus? = nil,
        risk: WorkflowRiskClass? = nil, securityRelevant: Bool? = nil, visibleChange: Bool? = nil,
        acceptance: WorkflowAcceptance? = nil,
    ) {
        self.document = document
        self.kind = kind
        self.criteria = criteria
        self.assessments = assessments
        self.evidence = evidence
        self.requestedSessionID = requestedSessionID
        self.linkedSession = linkedSession
        self.linkedGoalCreatedAt = linkedGoalCreatedAt
        self.decision = decision
        self.reportedStatus = reportedStatus
        self.risk = risk
        self.securityRelevant = securityRelevant
        self.visibleChange = visibleChange
        self.acceptance = acceptance
    }
}

/// A source report describes progress. Acceptance still requires current criterion assessments.
public enum WorkflowReportedStatus: String, Codable, Sendable { case open, working, waiting, acceptance }

public enum WorkflowWorkKind: String, Codable, Sendable { case code, documentation }

public struct WorkflowDocumentSource: Codable, Equatable, Sendable {
    public var path: String
    public var contractID: String
    public var taskID: String
    public var revision: String
    public var contentRevision: String

    public init(path: String, contractID: String, taskID: String, revision: String, contentRevision: String) {
        self.path = path
        self.contractID = contractID
        self.taskID = taskID
        self.revision = revision
        self.contentRevision = contentRevision
    }
}

public struct WorkflowCriterion: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public init(id: String, title: String) {
        self.id = id; self.title = title
    }
}

public enum WorkflowCriterionStatus: String, Codable, CaseIterable, Sendable {
    case open, passed, failed, unavailable
}

public struct WorkflowCriterionAssessment: Codable, Equatable, Sendable {
    public var criterionID: String
    public var status: WorkflowCriterionStatus
    public var contractRevision: String
    public var candidate: String
    public var environment: String
    public var evidenceReference: String
    public var summary: String
    public var recordedAt: Date

    public init(
        criterionID: String, status: WorkflowCriterionStatus, contractRevision: String,
        candidate: String, environment: String, evidenceReference: String, summary: String, recordedAt: Date,
    ) {
        self.criterionID = criterionID
        self.status = status
        self.contractRevision = contractRevision
        self.candidate = candidate
        self.environment = environment
        self.evidenceReference = evidenceReference
        self.summary = summary
        self.recordedAt = recordedAt
    }
}

public enum WorkflowStage: String, Codable, CaseIterable, Sendable {
    case briefing, documentation, implementation, visibleTest, focusedCheck, codeReview, security, delivery
}

public struct WorkflowStageEvidence: Codable, Equatable, Sendable {
    public var stage: WorkflowStage
    public var reference: String
    public var revision: String
    public var candidate: String?
    public var environment: String?
    public var summary: String?
    public var attestation: WorkflowEvidenceAttestation?

    public init(
        stage: WorkflowStage, reference: String, revision: String, candidate: String? = nil,
        environment: String? = nil, summary: String? = nil,
        attestation: WorkflowEvidenceAttestation? = nil,
    ) {
        self.stage = stage
        self.reference = reference
        self.revision = revision
        self.candidate = candidate
        self.environment = environment
        self.summary = summary
        self.attestation = attestation
    }
}
