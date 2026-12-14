import Foundation

/// Typed transport metadata only. The caller must renew its report/role authority before each effect.
/// This is never decoded from model proposals or inferred from instruction text.
public struct OrchestrationHandbackPurpose: Codable, Equatable, Sendable {
    public enum Recipient: String, Codable, Sendable { case projectLead, originalWorker }
    public let recipient: Recipient
    public let actionID: UUID
    public let target: OrchestrationSessionIdentity
    public let reportDigest: String
    public let sourceRevision: String
    public let originGoalCreatedAt: Int64

    public init(
        recipient: Recipient, actionID: UUID, target: OrchestrationSessionIdentity,
        reportDigest: String, sourceRevision: String, originGoalCreatedAt: Int64,
    ) {
        self.recipient = recipient; self.reportDigest = reportDigest; self.sourceRevision = sourceRevision
        self.originGoalCreatedAt = originGoalCreatedAt
        self.actionID = actionID; self.target = target
    }

    public var isValid: Bool {
        originGoalCreatedAt > 0 && reportDigest.count == 64 && target.threadID?.isEmpty == false
            && reportDigest.allSatisfy { $0.isHexDigit && !$0.isUppercase }
            && !sourceRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sourceRevision.utf8.count <= 2000
    }
}

public enum OrchestrationActionKind: String, Codable, Sendable {
    case followup
    /// A verified Cockpit peer note. It carries no user authority and never reactivates a blocked Goal.
    case peerInformation
    case quotaPause
    /// Asks the responsible project session to hand a bounded work package to a native subagent.
    case delegation
    /// Asks the session to wrap up: the goal is met or work only repeats checks without progress.
    case completion
    /// Answers a session's open question on the user's behalf within goal and policy.
    case answer
    /// The user's own message to the session, written in the Cockpit.
    case userReply
}

public enum OrchestrationDeliveryState: String, Codable, CaseIterable, Equatable, Sendable {
    case notRequested
    case proposed
    case preparingDelivery
    case sending
    case unknown
    case accepted
    case effective
    case superseded
    case failed
    case cancelled

    public var isResolved: Bool {
        switch self {
        case .notRequested, .effective, .superseded, .failed, .cancelled:
            true
        case .proposed, .preparingDelivery, .sending, .unknown, .accepted:
            false
        }
    }
}

/// Recorded only after this action directly paused and reread this exact native Goal.
/// A reconciled pause or a missing budget observation cannot manufacture this proof.
public struct OrchestrationQuotaPauseProof: Codable, Equatable, Sendable {
    public let createdAt: Int64
    public let objectiveSHA256: String
    public let tokenBudget: Int64?

    public init(createdAt: Int64, objectiveSHA256: String, tokenBudget: Int64?) {
        self.createdAt = createdAt; self.objectiveSHA256 = objectiveSHA256; self.tokenBudget = tokenBudget
    }

    private enum CodingKeys: String, CodingKey { case createdAt, objectiveSHA256, tokenBudget }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.tokenBudget) else {
            throw DecodingError.keyNotFound(
                CodingKeys.tokenBudget, .init(codingPath: decoder.codingPath, debugDescription: "Budget not observed"),
            )
        }
        createdAt = try values.decode(Int64.self, forKey: .createdAt)
        objectiveSHA256 = try values.decode(String.self, forKey: .objectiveSHA256)
        tokenBudget = try values.decodeIfPresent(Int64.self, forKey: .tokenBudget)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(objectiveSHA256, forKey: .objectiveSHA256)
        try values.encode(tokenBudget, forKey: .tokenBudget)
    }
}

public extension OrchestrationDecision {
    /// A recommendation the Cockpit recorded but did not deliver: the coordinator's view, not an
    /// instruction the session received.
    var isObservation: Bool {
        deliveryState == .notRequested
    }
}

public struct OrchestrationDecision: Codable, Equatable, Identifiable, Sendable {
    public let actionID: UUID
    public let taskID: OrchestrationTaskID
    public let target: OrchestrationSessionIdentity
    public var sourceRevision: Int
    public var taskInstructionRevision: UUID?
    public var policyRevision: Int
    public var mode: OrchestrationMode
    public var proposal: String
    public var deliveredInstruction: String?
    public var reason: String
    public var intendedModel: OrchestrationModelSelection?
    public var appliedModel: OrchestrationModelSelection?
    /// Requested child settings, never settings applied to the parent or proof of a child start.
    public var delegationModel: OrchestrationModelSelection?
    /// Explicit child effort also survives when its model is inherited from the parent.
    public var delegationReasoningEffort: String?
    /// Independent-session execution evidence; nil retains the historical native-child lane.
    public var independentWork: OrchestrationIndependentWorkIntent?
    public var configuredProvider: String?
    public var actionKind: OrchestrationActionKind?
    public var handbackPurpose: OrchestrationHandbackPurpose?
    public var nativeGoalCreatedAt: Int64?
    public var confirmedQuotaPause: OrchestrationQuotaPauseProof?
    public var deliveryState: OrchestrationDeliveryState
    public var outcome: String?
    /// The native turn this delivery started, used to show the session's reply.
    public var responseTurnID: String?
    /// The session's reply to this message, once its turn produced one.
    public var response: String?
    public var responseComplete: Bool?
    /// The entry this message answers, so the feed can show it as one conversation.
    public var inReplyTo: UUID?
    public var evidence: [OrchestrationEvidenceReference]
    public let createdAt: Date
    public var updatedAt: Date

    /// Independent child ownership has no other durable master edge. Retain it even after
    /// verification; maximumDecisionEntries refuses overflow. An archival package edge can later replace retention.
    public var isResolvedForRetention: Bool {
        deliveryState.isResolved && (independentWork == nil || independentWork?.state == .cancelled)
    }

    public var id: UUID {
        actionID
    }

    public init(
        actionID: UUID = UUID(),
        taskID: OrchestrationTaskID,
        target: OrchestrationSessionIdentity,
        sourceRevision: Int,
        taskInstructionRevision: UUID? = nil,
        policyRevision: Int,
        mode: OrchestrationMode,
        proposal: String,
        deliveredInstruction: String? = nil,
        reason: String,
        intendedModel: OrchestrationModelSelection? = nil,
        appliedModel: OrchestrationModelSelection? = nil,
        configuredProvider: String? = nil,
        deliveryState: OrchestrationDeliveryState = .notRequested,
        outcome: String? = nil,
        evidence: [OrchestrationEvidenceReference] = [],
        createdAt: Date,
        updatedAt: Date,
    ) {
        self.actionID = actionID
        self.taskID = taskID
        self.target = target
        self.sourceRevision = sourceRevision
        self.taskInstructionRevision = taskInstructionRevision
        self.policyRevision = policyRevision
        self.mode = mode
        self.proposal = proposal
        self.deliveredInstruction = deliveredInstruction
        self.reason = reason
        self.intendedModel = intendedModel
        self.appliedModel = appliedModel
        self.configuredProvider = configuredProvider
        self.deliveryState = deliveryState
        self.outcome = outcome
        self.evidence = evidence
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
