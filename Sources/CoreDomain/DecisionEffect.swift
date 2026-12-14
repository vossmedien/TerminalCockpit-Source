import Foundation

/// Evidence from the action boundary, not a model verdict or the configured steering mode.
/// No terminal text, question, prompt, path or free-form reason belongs in this record.
public struct DecisionEffect: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case sessionAssessmentSkipped
        case coordinatorRoundSkipped
        case questionPresented
        /// Confirms delivery of input, not successful execution of the command it contains.
        case terminalInputSubmitted
        case delegationStarted
        /// The model an external delegation's worker started with after Jev's recommendation.
        case externalWorkerModel
    }

    public enum Status: String, Codable, Sendable {
        case applied
        case prevented
        case fallback
        case failed
        /// A timeout or lost receipt cannot establish whether an action happened.
        case unknown
    }

    public enum Reason: String, Codable, Sendable {
        case confidencePassed, belowThreshold, shadowMode, disabled, emergencyStop
        case staleSituation, authorizationDenied, nativeAccepted, nativeRejected
        case transportFailure, missingEvidence
        /// The requester named a model or effort; it takes precedence.
        case requesterChoice
        /// The recommendation calls for no change, or no cheaper model of the provider is known.
        case notApplicable
    }

    public let id: UUID
    /// Stable at the action boundary across retries and verdicts for the same action.
    /// A new coordinator round gets a new ID even if it reuses a cached verdict.
    public let operationID: UUID
    /// Monotonic observation revision for this operation/kind; needed when ISO dates share a second.
    public let revision: UInt64
    public let at: Date
    public let kind: Kind
    public let status: Status
    public let reason: Reason

    public init(
        id: UUID = UUID(), operationID: UUID, revision: UInt64 = 0, at: Date = Date(),
        kind: Kind, status: Status, reason: Reason,
    ) {
        self.id = id
        self.operationID = operationID
        self.revision = revision
        self.at = at
        self.kind = kind
        self.status = status
        self.reason = reason
    }
}

/// Describes how a later comparison was obtained; observed behavior is not an independent quality label.
public enum DecisionOutcomeSource: String, Codable, Sendable {
    case coordinatorProxy
    case userReplyShape
    case actualResponder
    case turnContinuationHeuristic
    case nativeObservation
    case humanReview
    /// An external delegation's worker result; not a comparison for the session state verdict.
    case externalDelegationReport
}

/// Additive capability: callers can require evidence persistence without a silent no-op fallback.
/// Existing DecisionLogging implementations remain source-compatible.
public protocol DecisionEvidenceLogging: DecisionLogging {
    func recordEffect(id: UUID, effect: DecisionEffect) async
    func settle(id: UUID, outcome: String, source: DecisionOutcomeSource, at: Date) async
}
