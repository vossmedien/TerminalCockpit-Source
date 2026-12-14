import CoreDomain
import Foundation

/// The explicitly linked contract defines work; it never grants runtime or filesystem authority.
public struct WorkflowDocument: Decodable, Equatable, Sendable {
    public enum Kind: String, Decodable, Sendable {
        case code
        case documentation
    }

    public enum Status: String, Decodable, Sendable { case open, working, waiting, acceptance }

    public enum Stage: String, Decodable, Sendable {
        case briefing
        case documentation
        case implementation
        case visibleTest
        case focusedCheck
        case codeReview
        case security
        case delivery
    }

    public struct Criterion: Decodable, Equatable, Sendable {
        public let id: String
        public let title: String

        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    public struct Task: Decodable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let criterionIDs: [String]
        public let dependencies: [String]
        public let ownerSessionID: String?
        public let projectPath: String?
        public let decision: String?
        public let status: Status?
        /// Per-task override; the document default applies when omitted.
        public let risk: WorkflowRiskClass?
        public let securityRelevant: Bool?
        public let visibleChange: Bool?

        public init(
            id: String, title: String, criterionIDs: [String], dependencies: [String],
            ownerSessionID: String? = nil, projectPath: String? = nil, decision: String? = nil, status: Status? = nil,
            risk: WorkflowRiskClass? = nil, securityRelevant: Bool? = nil, visibleChange: Bool? = nil,
        ) {
            self.id = id
            self.title = title
            self.criterionIDs = criterionIDs
            self.dependencies = dependencies
            self.ownerSessionID = ownerSessionID
            self.projectPath = projectPath
            self.decision = decision
            self.status = status
            self.risk = risk
            self.securityRelevant = securityRelevant
            self.visibleChange = visibleChange
        }
    }

    public struct Evidence: Decodable, Equatable, Sendable {
        public let stage: Stage
        public let reference: String
        public let revision: String
        public let candidate: String?
        public let environment: String?
        public let summary: String?
        public let attestation: WorkflowEvidenceAttestation?

        public init(
            stage: Stage, reference: String, revision: String, candidate: String? = nil,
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

    public let schemaVersion: Int
    public let contractID: String
    public let revision: String
    public let kind: Kind
    public let risk: WorkflowRiskClass?
    public let securityRelevant: Bool?
    public let visibleChange: Bool?
    public let criteria: [Criterion]
    public let tasks: [Task]
    public let evidence: [Evidence]

    public init(
        schemaVersion: Int = 1, contractID: String, revision: String, kind: Kind,
        criteria: [Criterion], tasks: [Task], evidence: [Evidence] = [],
        risk: WorkflowRiskClass? = nil, securityRelevant: Bool? = nil, visibleChange: Bool? = nil,
    ) {
        self.schemaVersion = schemaVersion
        self.contractID = contractID
        self.revision = revision
        self.kind = kind
        self.risk = risk
        self.securityRelevant = securityRelevant
        self.visibleChange = visibleChange
        self.criteria = criteria
        self.tasks = tasks
        self.evidence = evidence
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, contractID, revision, kind, risk, securityRelevant, visibleChange
        case criteria, tasks, evidence
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        contractID = try values.decode(String.self, forKey: .contractID)
        revision = try values.decode(String.self, forKey: .revision)
        kind = try values.decode(Kind.self, forKey: .kind)
        risk = try values.decodeIfPresent(WorkflowRiskClass.self, forKey: .risk)
        securityRelevant = try values.decodeIfPresent(Bool.self, forKey: .securityRelevant)
        visibleChange = try values.decodeIfPresent(Bool.self, forKey: .visibleChange)
        criteria = try values.decode([Criterion].self, forKey: .criteria)
        tasks = try values.decode([Task].self, forKey: .tasks)
        evidence = try values.decodeIfPresent([Evidence].self, forKey: .evidence) ?? []
    }
}
