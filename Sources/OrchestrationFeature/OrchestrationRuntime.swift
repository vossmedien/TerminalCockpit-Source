import CodexAPI
import CoreDomain
import Foundation

public struct OrchestrationSessionContext: Equatable, Sendable {
    public let identity: OrchestrationSessionIdentity
    public let title: String
    public let workingDirectory: URL
    public let model: OrchestrationModelSelection?
    /// An exact bound task records a user selection made while the original was stopped.
    public let prefersConfiguredModelOnResume: Bool
    public let permissions: SessionPermissionConfiguration
    public let backendConfiguration: Data?
    public let nativeCoordinationConfiguration: Data?
    public let instructionSources: [String]
    public let usesTerminalInput: Bool
    /// The Cockpit's compaction limit for this lead's or worker's thread, applied again on a cold resume;
    /// nil keeps Codex's own. Kept apart from `backendConfiguration`, which identifies the configuration.
    public var autoCompactTokenLimit: Int?

    public init(
        identity: OrchestrationSessionIdentity,
        title: String,
        workingDirectory: URL,
        model: OrchestrationModelSelection? = nil,
        prefersConfiguredModelOnResume: Bool = false,
        permissions: SessionPermissionConfiguration = .restrictiveFallback,
        backendConfiguration: Data? = nil, nativeCoordinationConfiguration: Data? = nil,
        instructionSources: [String] = [],
        usesTerminalInput: Bool = false,
    ) {
        self.identity = identity
        self.title = title
        self.workingDirectory = workingDirectory
        self.model = model
        self.prefersConfiguredModelOnResume = prefersConfiguredModelOnResume
        self.permissions = permissions
        self.backendConfiguration = backendConfiguration
        self.nativeCoordinationConfiguration = nativeCoordinationConfiguration
        self.instructionSources = instructionSources
        self.usesTerminalInput = usesTerminalInput
    }
}

public struct OrchestrationFinding: Codable, Equatable, Sendable {
    public var taskID: UUID
    public var status: OrchestrationTaskStatus
    public var summary: String
    public var reason: String
    public var proposal: String?
    public var model: String?
    public var effort: String?
    public var evidence: [String]
    public var effectiveActionIDs: [UUID]?
    public var delegation: OrchestrationDelegationProposal?
    /// Set when the proposal asks the session to finish: goal met or checks repeat without progress.
    public var wrapUp: Bool?
    /// Set when the proposal answers the session's open question itself.
    public var answersQuestion: Bool?
    /// A short question only the user can decide; escalated as a notification.
    public var userQuestion: String?
    /// Why only the user can decide; a question without one of the fixed reasons is not asked.
    public var userQuestionReason: String?
    /// Answers to offer for an open question that names none itself (`OrchestrationSuggestedAnswers`).
    public var suggestedOptions: [String]?
}

/// The only reasons to ask the user: everything else the coordinator decides itself.
public enum OrchestrationUserQuestionReason: String, Codable, CaseIterable, Sendable {
    case credentials = "zugangsdaten"
    case costs = "kosten"
    case production = "produktion"
    case irreversible = "irreversibel"
    case scope = "umfang"
}

public struct OrchestrationDelegationProposal: Codable, Equatable, Sendable {
    public var title: String
    public var model: String?
    public var effort: String?
    /// nil uses the existing native-subagent instruction lane.
    public var independentWork: OrchestrationIndependentWork?
    /// Optional second independent package; both retain the user-constrained child selection.
    public var additionalIndependentWork: OrchestrationIndependentWork?
}

public struct OrchestrationAssessment: Sendable {
    public let threadID: String
    public let findings: [OrchestrationFinding]
    public let tokensUsed: Int?
    /// The coordinator's answer to the latest open user chat message, if any.
    public let reply: String?
    /// The thread's cumulative breakdown as the provider reports it, cached input apart.
    public var usage: TokenUsage?
    /// The model that actually answered, e.g. after a provider reroute.
    public var model: String?

    public init(
        threadID: String, findings: [OrchestrationFinding], tokensUsed: Int?, reply: String? = nil,
        usage: TokenUsage? = nil, model: String? = nil,
    ) {
        self.threadID = threadID
        self.findings = findings
        self.tokensUsed = tokensUsed
        self.reply = reply
        self.usage = usage
        self.model = model
    }
}

public struct OrchestrationDeliveryReceipt: Sendable {
    public let turnID: String
    public let appliedModel: OrchestrationModelSelection?
    /// Who received the message, as the journal names it ("Codex", "Claude").
    public let recipient: String
    /// Whether `turnID` names a real turn; a provider without turn IDs passes a placeholder.
    public let hasTurnID: Bool

    public init(
        turnID: String, appliedModel: OrchestrationModelSelection? = nil, recipient: String = "Codex",
        hasTurnID: Bool = true,
    ) {
        self.turnID = turnID
        self.appliedModel = appliedModel
        self.recipient = recipient
        self.hasTurnID = hasTurnID
    }

    public var outcome: String {
        let delivered = String(localized: "Zugestellt an \(recipient)", bundle: .main)
        return hasTurnID ? "\(delivered) · Turn \(turnID)" : delivered
    }
}

/// Persisted before native transport so an interrupted peer delivery can reconcile without a resend.
public enum OrchestrationDeliveryTarget: Equatable, Sendable {
    case activeTurn(String)
    case newTurn
}

public enum OrchestrationRuntimeEvent: Sendable {
    case changed(accountID: AccountID, threadID: String)
    case resyncRequired(accountID: AccountID)
    case unavailable(accountID: AccountID)
}

/// Whether a coordinator run may read project files (review aec9bce3, P1-1). Only the user's own chat
/// question, typed on the Mac or sent from the iPhone, reads; agent information, external user tasks,
/// schedules, session requests and automatic assessments run without tools.
public enum OrchestrationCoordinatorReads: Sendable {
    case none
    case userQuestion
}

public protocol OrchestrationRuntime: OrchestrationPermissionUpdating {
    /// A requirement, not only an extension member: calls through `any OrchestrationRuntime`
    /// must reach the concrete runtime instead of the unavailable default.
    func reactivatePausedGoal(for context: OrchestrationSessionContext) async throws -> Bool
    func reactivatePausedGoal(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
    func reactivatePausedGoal(
        for context: OrchestrationSessionContext, origin: CodexGoalMutationOrigin,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
    func pauseGoalForQuota(
        for context: OrchestrationSessionContext,
        expectedGoalCreatedAt: Int64,
        authorize: @Sendable () async throws -> Void,
    ) async throws -> Bool
    func models(accountID: AccountID) async throws -> [CodexModelOption]
    /// Model IDs of the login a Claude coordinator runs on; empty where none is known.
    func claudeCoordinatorModelIDs() async -> [String]
    /// The register's model for the Claude coordinator under automatic choice, confirmed by its
    /// login's catalog, with the configured effort or the nearest one it offers; nil keeps `configured`.
    func claudeRegisterCoordinatorModel(configured: OrchestrationModelSelection) async
        -> OrchestrationModelSelection?
    func snapshot(for context: OrchestrationSessionContext) async throws -> OrchestrationRuntimeSnapshot
    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment
    /// A runtime without project reads drops `reads`: unknown means no tools.
    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?, reads: OrchestrationCoordinatorReads,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment
    /// Invoked only when the runtime is about to submit the prompt to its provider.
    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?, reads: OrchestrationCoordinatorReads,
        authorize: @escaping @Sendable () async throws -> Void,
        willDispatch: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment
    func deliver(
        _ decision: OrchestrationDecision, expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt
    /// Runtimes without a durable pretransport receipt reject native peer delivery.
    func deliver(
        _ decision: OrchestrationDecision, expected: OrchestrationRuntimeSnapshot,
        model: OrchestrationModelSelection?,
        prepareTransport: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt
    func reconcile(
        _ decision: OrchestrationDecision,
        for context: OrchestrationSessionContext,
    ) async throws -> OrchestrationDeliveryReceipt?
    func events() async -> AsyncStream<OrchestrationRuntimeEvent>
    func cancelEvaluation() async
    /// Forgets the coordinator's thread for the account, so the next call starts fresh.
    func startFreshCoordinatorThread(accountID: AccountID) async
    func startFreshCoordinatorThread(
        accountID: AccountID, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws
    func currentCoordinatorThreadID(accountID: AccountID) async -> String?
}

public extension OrchestrationRuntime {
    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?, reads _: OrchestrationCoordinatorReads,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await evaluate(accountID: accountID, threadID: threadID, prompt: prompt, model: model, authorize: authorize)
    }

    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?, reads: OrchestrationCoordinatorReads,
        authorize: @escaping @Sendable () async throws -> Void,
        willDispatch: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await willDispatch()
        return try await evaluate(
            accountID: accountID, threadID: threadID, prompt: prompt, model: model, reads: reads, authorize: authorize,
        )
    }

    func deliver(
        _: OrchestrationDecision, expected _: OrchestrationRuntimeSnapshot,
        model _: OrchestrationModelSelection?,
        prepareTransport _: @escaping @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        throw OrchestrationError.unavailable
    }

    func claudeCoordinatorModelIDs() async -> [String] {
        []
    }

    func claudeRegisterCoordinatorModel(configured _: OrchestrationModelSelection) async
        -> OrchestrationModelSelection? {
        nil
    }

    func startFreshCoordinatorThread(accountID _: AccountID) async {}
    func startFreshCoordinatorThread(
        accountID _: AccountID, authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws {
        throw OrchestrationError.unavailable
    }

    func currentCoordinatorThreadID(accountID _: AccountID) async -> String? {
        nil
    }

    func pauseGoalForQuota(
        for _: OrchestrationSessionContext, expectedGoalCreatedAt _: Int64,
        authorize _: @Sendable () async throws -> Void,
    ) async throws -> Bool {
        throw OrchestrationError.unavailable
    }
}
