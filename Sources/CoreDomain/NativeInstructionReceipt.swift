import Foundation

/// A future worker's immutable launch contract, not a running process or a native Goal receipt.
/// Stored inside the existing receipt payload before any launch side effect.
public struct NativeInstructionLaunchPlan: Codable, Equatable, Sendable {
    public let handoffID: String
    public let contractDigest: String
    public let workingDirectory: String
    public let providerIdentifier: String
    public let model: String
    public let reasoningEffort: String
    public let permissions: SessionPermissionConfiguration
    public let parentSessionID: SessionID?
    public let parentAccountID: AccountID?
    public let parentThreadID: String?
    public let requestedGoalDigest: String?
    /// Declared recommendation provenance; does not prove Jev selection or application.
    public let decisionID: UUID?
    public let branch: String?
    /// Exact ownership declared before launch, including direct handoffs without a work-package draft.
    public let ownedFiles: [String]?
    /// Set: the worker starts in its provider's native plan mode; nil in plans without a plan start.
    public let planApproval: SessionPlanApproval?
    /// The applied task class; the worker's compaction window follows it. Absent in plans of older builds.
    public let taskClass: DelegationTaskClass?
    /// The delegator's placement wish (`local` keeps the worker here). Absent in plans of older builds.
    public let placement: DelegationPlacement?
    /// Native agent mode (`plan`, `teamwork`, `goal`, `standard`); nil in plans of older builds.
    public let agentMode: NativeAgentMode?

    public init(
        handoffID: String, contractDigest: String, workingDirectory: String, providerIdentifier: String,
        model: String, reasoningEffort: String, permissions: SessionPermissionConfiguration,
        parentSessionID: SessionID? = nil, parentAccountID: AccountID? = nil, parentThreadID: String? = nil,
        requestedGoalDigest: String? = nil, decisionID: UUID? = nil, branch: String? = nil,
        planApproval: SessionPlanApproval? = nil,
        ownedFiles: [String]? = nil, taskClass: DelegationTaskClass? = nil,
        placement: DelegationPlacement? = nil, agentMode: NativeAgentMode? = nil,
    ) {
        self.handoffID = handoffID
        self.contractDigest = contractDigest
        self.workingDirectory = workingDirectory
        self.providerIdentifier = providerIdentifier
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.permissions = permissions
        self.parentSessionID = parentSessionID
        self.parentAccountID = parentAccountID
        self.parentThreadID = parentThreadID
        self.requestedGoalDigest = requestedGoalDigest
        self.decisionID = decisionID
        self.branch = branch
        self.ownedFiles = ownedFiles
        self.planApproval = planApproval
        self.taskClass = taskClass
        self.placement = placement
        self.agentMode = agentMode
    }
}

public enum NativeInstructionLaunchState: String, Codable, Equatable, Sendable {
    case planned
    case launching
    /// A process may have started; absence of a process is not permission to repeat the launch.
    case unknown
    case bound
}

/// A dispatch target, captured from current session/runtime state rather than a display name.
public struct NativeInstructionTarget: Codable, Equatable, Sendable {
    public let sessionID: SessionID
    public let projectID: ProjectID
    public let accountID: AccountID
    public let threadID: String?
    public let engineIdentifier: String
    public let runtimeRevision: String?

    public init(
        sessionID: SessionID, projectID: ProjectID, accountID: AccountID, threadID: String?,
        engineIdentifier: String, runtimeRevision: String?,
    ) {
        self.sessionID = sessionID
        self.projectID = projectID
        self.accountID = accountID
        self.threadID = threadID
        self.engineIdentifier = engineIdentifier
        self.runtimeRevision = runtimeRevision
    }
}

/// No prompt/body copy. The queue retains the payload; this receipt retains its identity.
public struct NativeInstructionReceipt: Codable, Equatable, Sendable {
    /// A worker's first brief, via the orchestrator or straight from a bound project lead (TC#101).
    public static let firstBriefScopes: Set<String> = ["worker-handoff", "autonomous-worker"]

    /// Case-iterable so the restart table and its tests can require a row for every stored phase.
    public enum Phase: String, Codable, CaseIterable, Sendable {
        case waiting
        case sending
        /// The transport submitted input. This alone does not prove native turn acceptance.
        case submitted
        case accepted
        /// A previous send may have happened. Reconcile; never automatically resend it.
        case unknown
        case rejected
        case failed
        case resultSubmitted
        case verified
    }

    public let receiptID: UUID
    public let intentID: String
    public let payloadDigest: String
    public let target: NativeInstructionTarget
    public let queuedAt: Date
    public var updatedAt: Date
    public var phase: Phase
    /// Incremented only by a successful durable compare-and-swap.
    public var revision: Int
    public var sendingAt: Date?
    /// Native turns already present before input. Historical identical text is not a receipt.
    public var baselineTurnIDs: [String]?
    /// The active turn selected immediately before `turn/steer`. The receipt ID is sent as that
    /// request's client user-message ID; reconciliation may inspect only this turn when present.
    public var nativeTargetTurnID: String?
    public var detail: String?
    public var nativeTurnID: String?
    /// A fresh provisional CLI may establish its first thread after input. Existing targets
    /// keep their original thread; a new binding needs materialization evidence for this runtime.
    public var observedThreadID: String?
    /// Automation intents wait if their policy callback is unavailable after restart.
    /// The caller revalidates this durable authority key immediately before transport input.
    public var authorizationID: String?
    /// Immutable original parent/child authority for a worker result, separate from its short grant reference.
    public var workerReportAuthority: String?
    public static let maximumWorkerReportAuthorityBytes = 65536
    public var authorizationScope: String?
    /// Immutable project authority, also checked when Companion supplies the device authority.
    public var projectLead: ProjectLeadBinding?
    /// A stopped lead captures its frontend generation once, after an exact-thread reopening.
    public var projectLeadRuntimeRevision: String?
    /// Set once when this input was not sent at the lead it named: it went to the project's current
    /// lead as that lead's ordinary durable input. The old intent stays closed, so a repeat, a
    /// restart or a second lead change cannot deliver it twice.
    public var forwardedTo: ProjectLeadBinding?
    /// Create-only request for an existing bound Codex thread; never a worker launch.
    public var goalRequest: NativeInstructionGoalRequest?
    /// Observed native state, not causal create_goal evidence or Goal completion.
    public var goalObservation: NativeInstructionGoalObservation?
    /// Legacy nil stays nil. A reserved target never acquires a fabricated process revision.
    public let launchPlan: NativeInstructionLaunchPlan?
    public var launchState: NativeInstructionLaunchState?
    public var launchBeganAt: Date?
    /// Observed process provenance, separate from the immutable planned target.
    public var observedRuntimeRevision: String?
    /// The original generation survives one recovery of a conclusively unsent, threadless launch.
    public var recoveredFromRuntimeRevision: String?
    /// When a Claude worker brief the transcript shows unsent went back to waiting after a restart
    /// or a stall. Set once: a second recovery is refused and the brief stays visibly undelivered.
    public var unsentRedeliveryAt: Date?

    public var needsGoalObservation: Bool {
        goalRequest != nil && goalObservation == nil
            && [.sending, .submitted, .unknown, .accepted, .resultSubmitted].contains(phase)
    }

    public var dispatchRuntimeRevision: String? {
        launchPlan == nil ? target.runtimeRevision ?? projectLeadRuntimeRevision
            : launchState == .bound ? observedRuntimeRevision : nil
    }

    public init(
        receiptID: UUID, intentID: String, payloadDigest: String, target: NativeInstructionTarget,
        queuedAt: Date, updatedAt: Date, phase: Phase, launchPlan: NativeInstructionLaunchPlan? = nil,
    ) {
        self.receiptID = receiptID
        self.intentID = intentID
        self.payloadDigest = payloadDigest
        self.target = target
        self.queuedAt = queuedAt
        self.updatedAt = updatedAt
        self.phase = phase
        revision = 0
        sendingAt = nil
        baselineTurnIDs = nil
        nativeTargetTurnID = nil
        detail = nil
        nativeTurnID = nil
        observedThreadID = nil
        authorizationID = nil
        workerReportAuthority = nil
        authorizationScope = nil
        projectLead = nil
        projectLeadRuntimeRevision = nil
        forwardedTo = nil
        goalRequest = nil
        goalObservation = nil
        self.launchPlan = launchPlan
        launchState = launchPlan == nil ? nil : .planned
        launchBeganAt = nil
        observedRuntimeRevision = nil
        recoveredFromRuntimeRevision = nil
        unsentRedeliveryAt = nil
    }
}

/// The immutable queued body is stored once beside its receipt. UI projections expose only
/// the receipt; they must not copy prompt text into inbox events or diagnostic logs.
public struct NativeInstructionRecord: Codable, Equatable, Sendable {
    public static let maximumTextBytes = 1_048_576
    public static let maximumIntentIDBytes = 1024
    /// Bounds recovery without silently abandoning an older waiting intent.
    public static let maximumPending = 200
    public var receipt: NativeInstructionReceipt
    public let text: String
    public let senderIdentifier: String
    /// Stable package IDs and criteria, persisted before input and bound to the observed owner later.
    public let workDraft: NativeInstructionWorkDraft?

    public init(
        receipt: NativeInstructionReceipt, text: String, senderIdentifier: String,
        workDraft: NativeInstructionWorkDraft? = nil,
    ) {
        self.receipt = receipt
        self.text = text
        self.senderIdentifier = senderIdentifier
        self.workDraft = workDraft
    }
}

public enum NativeInstructionReadiness: Sendable {
    case ready
    case wait(String)
    case reject(String)
}
