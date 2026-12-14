import Foundation

/// How much care a piece of work needs. The four questions from the quality guideline decide it:
/// outage cost, rebuild cost, dependants and maintenance. `nil` means the existing contract was
/// written before classification and keeps its previous gate until someone classifies it.
public enum WorkflowRiskClass: String, Codable, CaseIterable, Sendable {
    case throwaway
    case internalTool = "internal"
    case productive
}

/// The required evidence for one task. Pure value logic; no I/O and no UI strings.
public struct WorkflowQualityProfile: Equatable, Sendable {
    public let risk: WorkflowRiskClass?
    public let kind: WorkflowWorkKind
    public let securityRelevant: Bool
    public let visibleChange: Bool

    public init(
        risk: WorkflowRiskClass?, kind: WorkflowWorkKind,
        securityRelevant: Bool = false, visibleChange: Bool = false,
    ) {
        self.risk = risk
        self.kind = kind
        self.securityRelevant = securityRelevant
        self.visibleChange = visibleChange
    }

    public var isClassified: Bool {
        risk != nil
    }

    /// Legacy contracts without criteria keep the manual path; existing criteria stay mandatory.
    public func requiresCriteria(hasCriteria: Bool) -> Bool {
        switch risk {
        case .none: hasCriteria
        case .throwaway: false
        case .internalTool, .productive: true
        }
    }

    /// Ordered so the UI and persisted documents read the same sequence.
    public var requiredStages: [WorkflowStage] {
        switch risk {
        case .none, .throwaway:
            []
        case .internalTool:
            baseStages + flagStages
        case .productive:
            baseStages + (kind == .code ? [.codeReview] : []) + flagStages
        }
    }

    private var baseStages: [WorkflowStage] {
        kind == .code ? [.focusedCheck] : [.documentation]
    }

    private var flagStages: [WorkflowStage] {
        (visibleChange ? [.visibleTest] : []) + (securityRelevant ? [.security] : [])
    }

    /// Productive reviews must come from a context other than the builder.
    public var requiresIndependentReview: Bool {
        risk == .productive && kind == .code
    }

    /// Compact token for the contract revision. `nil` keeps the legacy bytes unchanged.
    public var contractToken: String? {
        guard risk != nil else { return nil }
        return [
            risk?.rawValue ?? "", kind.rawValue, securityRelevant ? "security" : "",
            visibleChange ? "visible" : "",
        ].joined(separator: "|")
    }
}

/// A named person/session accepts the current contract revision. Never bypasses required stages.
public struct WorkflowAcceptance: Codable, Equatable, Sendable {
    public var acceptedBy: String
    public var candidate: String
    public var note: String
    public var contractRevision: String
    public var recordedAt: Date

    public init(
        acceptedBy: String, candidate: String, note: String, contractRevision: String,
        recordedAt: Date = Date(),
    ) {
        self.acceptedBy = acceptedBy
        self.candidate = candidate
        self.note = note
        self.contractRevision = contractRevision
        self.recordedAt = recordedAt
    }
}

/// Who supplied a stage evidence and whether that context was independent from the builder.
public struct WorkflowEvidenceAttestation: Codable, Equatable, Sendable {
    public enum Method: String, Codable, CaseIterable, Sendable {
        case nativeCodexReview = "native-codex-review"
        case claudeReview = "claude-review"
        case humanReview = "human-review"
        case independentSession = "independent-session"
        case securityScan = "security-scan"
        case other
    }

    public var method: Method
    public var independent: Bool
    public var reference: String?

    public init(method: Method, independent: Bool, reference: String? = nil) {
        self.method = method
        self.independent = independent
        self.reference = reference
    }
}

/// A concrete reason why the current contract revision is not acceptable yet.
public enum WorkflowAcceptanceBlocker: Equatable, Sendable {
    case criteriaMissing
    case criteriaOpen(Int)
    case stageMissing(WorkflowStage)
    case stageStale(WorkflowStage)
    case reviewNotIndependent
    case manualAcceptanceMissing
    case manualAcceptanceStale

    /// Only these may be resolved by the named acceptance action; evidence stays mandatory.
    public var isManualAcceptance: Bool {
        switch self {
        case .manualAcceptanceMissing, .manualAcceptanceStale: true
        default: false
        }
    }
}

/// Shown as a warning, never as a hard block: legacy work stays readable until it is classified.
public enum WorkflowQualityNotice: Equatable, Sendable {
    case riskMissing
}

/// The explicit classification a task editor writes. `nil` keeps the task unclassified.
public struct WorkflowQualitySelection: Equatable, Sendable {
    public var risk: WorkflowRiskClass?
    public var securityRelevant: Bool
    public var visibleChange: Bool

    public init(
        risk: WorkflowRiskClass?, securityRelevant: Bool = false, visibleChange: Bool = false,
    ) {
        self.risk = risk
        self.securityRelevant = securityRelevant
        self.visibleChange = visibleChange
    }
}
