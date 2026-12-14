import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI

/// Durable original resume identity, without credentials, a new Goal or an input to replay.
public struct SessionSleepAnchor: Codable, Equatable, Sendable {
    public struct Goal: Codable, Equatable, Sendable {
        public let objective: String
        public let state: String
        public let tokenBudget: Int64?
        public let createdAt: Int64?

        public init(_ goal: CodexThreadGoalSnapshot) {
            objective = goal.objective
            state = goal.state.rawValue
            tokenBudget = goal.tokenBudget
            createdAt = goal.createdAt
        }
    }

    public let reference: PersistedSessionReference
    public let provider: String
    public let runtimeIdentifier: String
    public let goal: Goal?
    public let completedTurnID: String
    /// A confirmed native completion, never the last status repaint.
    public let completedAt: Date

    /// Recheck decoded records as well as newly constructed anchors.
    public var isValid: Bool {
        reference.threadID?.isEmpty == false && reference.workingDirectory?.hasPrefix("/") == true
            && !provider.isEmpty && !runtimeIdentifier.isEmpty && runtimeIdentifier != "unconnected"
            && !completedTurnID.isEmpty && completedAt.timeIntervalSince1970.isFinite
            &&
            (goal == nil ||
                (goal?.createdAt != nil && goal.flatMap { CodexThreadGoalState(rawValue: $0.state) } != nil))
    }

    public init?(
        reference: PersistedSessionReference, provider: String, runtimeIdentifier: String,
        goal: CodexThreadGoalSnapshot?, completedTurnID: String, completedAt: Date,
    ) {
        guard reference.threadID?.isEmpty == false,
              reference.workingDirectory?.hasPrefix("/") == true,
              !provider.isEmpty, !runtimeIdentifier.isEmpty, runtimeIdentifier != "unconnected",
              !completedTurnID.isEmpty, completedAt.timeIntervalSince1970.isFinite,
              goal == nil || goal?.createdAt != nil else { return nil }
        self.reference = reference
        self.provider = provider
        self.runtimeIdentifier = runtimeIdentifier
        self.goal = goal.map(Goal.init)
        self.completedTurnID = completedTurnID
        self.completedAt = completedAt
    }

    /// The same sleep after its configuration switched while it slept (account, model, effort or
    /// permissions): session, project, thread, history store, folder, memory, Computer Use, backend
    /// runtime, Goal and completed turn stay exactly as recorded. Anything else is another original.
    public func rebound(to current: PersistedSessionReference) -> Self? {
        guard current.id == reference.id, current.projectID == reference.projectID,
              current.threadID == reference.threadID, current.workingDirectory == reference.workingDirectory,
              current.effectiveHistoryAccountID == reference.effectiveHistoryAccountID,
              current.memory == reference.memory, current.computerUsePolicy == reference.computerUsePolicy
        else { return nil }
        return .init(
            reference: current, provider: provider, runtimeIdentifier: runtimeIdentifier, goal: goal,
            completedTurnID: completedTurnID, completedAt: completedAt,
        )
    }

    private init(
        reference: PersistedSessionReference, provider: String, runtimeIdentifier: String, goal: Goal?,
        completedTurnID: String, completedAt: Date,
    ) {
        self.reference = reference
        self.provider = provider
        self.runtimeIdentifier = runtimeIdentifier
        self.goal = goal
        self.completedTurnID = completedTurnID
        self.completedAt = completedAt
    }

    /// Presentation title/timestamp changes do not change a native binding or reset inactivity.
    public func matches(_ current: PersistedSessionReference, provider: String) -> Bool {
        self.provider == provider && reference.id == current.id && reference.projectID == current.projectID
            && reference.accountID == current.accountID
            && reference.effectiveHistoryAccountID == current.effectiveHistoryAccountID
            && reference.threadID == current.threadID && reference.workingDirectory == current.workingDirectory
            && reference.model == current.model && reference.reasoning == current.reasoning
            && reference.permissions == current.permissions && reference.memory == current.memory
            && reference.computerUsePolicy == current.computerUsePolicy
    }
}

public enum SessionSleepReason: String, Codable, Sendable {
    case inactivity
    case memoryPressure
    case manual
}

/// Interrupted transitions remain unknown on restore; neither phase grants automatic replay.
public struct SessionSleepRecord: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case preparing
        case sleeping
        case resuming
        case awake
        case unknown
    }

    public let anchor: SessionSleepAnchor
    public let reason: SessionSleepReason
    public let phase: Phase
    public let updatedAt: Date
    public let frontendEnded: Bool
    public let backend: SessionSleepBackendOutcome
    public let diagnostic: String?

    public init(
        anchor: SessionSleepAnchor, reason: SessionSleepReason, phase: Phase, updatedAt: Date = Date(),
        frontendEnded: Bool = false, backend: SessionSleepBackendOutcome = .unknown, diagnostic: String? = nil,
    ) {
        self.anchor = anchor
        self.reason = reason
        self.phase = phase
        self.updatedAt = updatedAt
        self.frontendEnded = frontendEnded
        self.backend = backend
        self.diagnostic = diagnostic
    }

    public var blocksPassiveRestore: Bool {
        phase != .awake
    }

    /// A sleep that ended the original CLI and then stopped before a confirmed backend outcome.
    /// Only these sleep outcomes qualify; an interrupted resume may have started a new frontend,
    /// so it becomes stranded only once `settled` observed that no frontend runs.
    public var isStranded: Bool {
        phase == .unknown && frontendEnded
            && ["sleepInterrupted", "backendEndUnconfirmed", Self.settledEndDiagnostic].contains(diagnostic)
    }

    static let settledEndDiagnostic = "frontendEndSettled"

    /// Settles an unknown record against the observed tile, outside any sleep/resume transaction:
    /// a running frontend is awake (19.10.: 416DD3 ran on with a sleep stop that never confirmed),
    /// a tile without any frontend is a stranded sleep its next input or resume restores. Nil keeps
    /// the record. Only callers that saw no transition in flight may pass an observation.
    public func settled(frontendRunning: Bool, at now: Date = Date()) -> Self? {
        guard phase == .unknown else { return nil }
        if frontendRunning {
            return .init(anchor: anchor, reason: reason, phase: .awake, updatedAt: now)
        }
        guard !isStranded else { return nil }
        return .init(
            anchor: anchor, reason: reason, phase: .unknown, updatedAt: now, frontendEnded: true,
            backend: backend, diagnostic: Self.settledEndDiagnostic,
        )
    }

    /// Explicit resume restores the same original from a confirmed sleep or a stranded one.
    public var isResumable: Bool {
        phase == .sleeping && frontendEnded && backend != .unknown || isStranded
    }

    /// This record with its anchor moved to a switched configuration; nil when the anchor would not
    /// stay the same original (`SessionSleepAnchor.rebound`).
    public func rebound(to current: PersistedSessionReference, at now: Date = Date()) -> Self? {
        anchor.rebound(to: current).map {
            .init(
                anchor: $0, reason: reason, phase: phase, updatedAt: now, frontendEnded: frontendEnded,
                backend: backend, diagnostic: diagnostic,
            )
        }
    }

    public func restored() -> Self {
        guard phase == .preparing || phase == .resuming else { return self }
        return .init(
            anchor: anchor, reason: reason, phase: .unknown, frontendEnded: frontendEnded, backend: backend,
            diagnostic: "transitionInterrupted",
        )
    }
}

public enum SessionSleepBackendOutcome: String, Codable, Sendable {
    case ended
    /// Other verified active claims retain the backend. Only this session's frontend ended.
    case retainedShared
    case unknown
}
