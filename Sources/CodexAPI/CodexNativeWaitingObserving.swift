import Foundation

/// A freshly observed native turn that Codex currently holds for user input or approval.
public struct CodexNativeWaitingOccurrence: Equatable, Sendable {
    public let threadID: String
    public let status: CodexSessionStatus
    public let activeTurnID: String
    public let occurrenceID: String
    /// Observation metadata only; it is never part of the occurrence identity.
    public let capturedAt: Date

    public init(
        threadID: String, status: CodexSessionStatus, activeTurnID: String,
        occurrenceID: String, capturedAt: Date,
    ) {
        self.threadID = threadID
        self.status = status
        self.activeTurnID = activeTurnID
        self.occurrenceID = occurrenceID
        self.capturedAt = capturedAt
    }
}

/// One live Codex approval server request observed on the bound native app-server connection (TC#270).
public struct CodexNativePendingApproval: Equatable, Sendable {
    public let occurrenceID: String
    public let threadID: String
    public let turnID: String
    public let itemID: String
    public let approvalID: String?
    public let method: String
    public let summary: String
    public let connectionID: String
    public let capturedAt: Date

    public init(
        occurrenceID: String, threadID: String, turnID: String, itemID: String,
        approvalID: String? = nil, method: String, summary: String, connectionID: String,
        capturedAt: Date = Date(),
    ) {
        self.occurrenceID = occurrenceID
        self.threadID = threadID
        self.turnID = turnID
        self.itemID = itemID
        self.approvalID = approvalID
        self.method = method
        self.summary = summary
        self.connectionID = connectionID
        self.capturedAt = capturedAt
    }
}

/// A source read; missing questions are not evidence that an earlier question was answered.
public struct CodexNativeWaitingSnapshot: Equatable, Sendable {
    public static let maximumRecentUserInputs = 8
    public let threadID: String
    public let pending: CodexNativeWaitingOccurrence?
    public let resolvedOccurrenceIDs: [String]
    /// Historical async calls without exact reply references. These never authorize terminal
    /// ignore or establish whether a native question is currently open.
    public let pendingAsyncQuestions: [CodexAsyncQuestionOccurrence]
    public let resolvedAsyncOccurrenceIDs: [String]
    /// Bounded original calls, including those whose exact reply reference was already observed.
    /// These retain source content and times without granting live or reply authority.
    public let observedAsyncQuestions: [CodexAsyncQuestionOccurrence]
    /// Only item events received on the currently bound native connection. Historical reads
    /// never populate these fields or grant answer authority.
    public let liveAsyncConnectionID: String?
    public let liveAsyncQuestions: [CodexAsyncQuestionOccurrence]
    /// A nonblocking server request may be presented, but never answered through the async steer path.
    public let liveAsyncServerRequestOccurrenceIDs: [String]
    public let closedLiveAsyncOccurrenceIDs: [String]
    public let resolvedLiveAsyncOccurrenceIDs: [String]
    /// Exact committed user-message text from this live connection, keyed by its question.
    /// History and RPC acknowledgements never populate this bounded proof.
    public let resolvedLiveAsyncReplyTexts: [String: String]
    /// The last complete, dated native user-message records, in rollout order. Callers distinguish
    /// human and automatic input; these never resolve a pending question by their text alone.
    public let recentUserInputs: [CodexNativeUserInput]
    /// Native rollout lifecycle/item events, independent of a completed Goal or a reader's
    /// `notLoaded` turn reconstruction. A terminal's busy turn is never inferred from text.
    public let activeTurnID: String?
    /// The latest observed turn ended in the complete original rollout. A later turn context
    /// clears this proof; an incomplete file tail cannot provide it.
    public let endedTurnID: String?
    /// Immediate predecessor observed in the same complete original rollout. Missing evidence
    /// never fills this from visible messages or another snapshot.
    public let previousEndedTurnID: String?
    /// A loaded native status or a dated turn lifecycle, rather than an empty fallback snapshot.
    public let hasTurnActivityEvidence: Bool
    /// Explicit status from the same native thread read; an absent question never implies idle.
    public let nativeThreadStatus: CodexSessionStatus?
    /// Live approval server requests received on the currently bound native connection (TC#270).
    public let liveApprovals: [CodexNativePendingApproval]
    public let capturedAt: Date

    public init(
        threadID: String, pending: CodexNativeWaitingOccurrence?, resolvedOccurrenceIDs: [String] = [],
        capturedAt: Date = Date(),
        pendingAsyncQuestions: [CodexAsyncQuestionOccurrence] = [], resolvedAsyncOccurrenceIDs: [String] = [],
        observedAsyncQuestions: [CodexAsyncQuestionOccurrence]? = nil,
        recentUserInputs: [CodexNativeUserInput] = [],
        liveAsyncConnectionID: String? = nil, liveAsyncQuestions: [CodexAsyncQuestionOccurrence] = [],
        liveAsyncServerRequestOccurrenceIDs: [String] = [],
        closedLiveAsyncOccurrenceIDs: [String] = [],
        resolvedLiveAsyncOccurrenceIDs: [String] = [],
        resolvedLiveAsyncReplyTexts: [String: String] = [:],
        activeTurnID: String? = nil,
        endedTurnID: String? = nil,
        previousEndedTurnID: String? = nil,
        hasTurnActivityEvidence: Bool = false,
        nativeThreadStatus: CodexSessionStatus? = nil,
        liveApprovals: [CodexNativePendingApproval] = [],
    ) {
        self.threadID = threadID
        self.pending = pending
        self.resolvedOccurrenceIDs = Array(resolvedOccurrenceIDs.prefix(200))
        self.capturedAt = capturedAt
        self.pendingAsyncQuestions = Array(pendingAsyncQuestions.prefix(200))
        self.resolvedAsyncOccurrenceIDs = Array(resolvedAsyncOccurrenceIDs.prefix(200))
        self.observedAsyncQuestions = Array((observedAsyncQuestions ?? pendingAsyncQuestions).prefix(200))
        self.recentUserInputs = Array(recentUserInputs.suffix(Self.maximumRecentUserInputs))
        self.liveAsyncConnectionID = liveAsyncConnectionID
        self.liveAsyncQuestions = Array(liveAsyncQuestions.prefix(200))
        let liveIDs = Set(self.liveAsyncQuestions.map(\.occurrenceID))
        self.liveAsyncServerRequestOccurrenceIDs = Array(Set(liveAsyncServerRequestOccurrenceIDs)
            .intersection(liveIDs).prefix(200)).sorted()
        self.closedLiveAsyncOccurrenceIDs = Array(closedLiveAsyncOccurrenceIDs.suffix(200))
        self.resolvedLiveAsyncOccurrenceIDs = Array(resolvedLiveAsyncOccurrenceIDs.suffix(200))
        let resolvedLive = Set(self.resolvedLiveAsyncOccurrenceIDs)
        self.resolvedLiveAsyncReplyTexts = resolvedLiveAsyncReplyTexts.filter {
            resolvedLive.contains($0.key) && $0.value.utf8.count <= 256 * 1024
        }
        self.activeTurnID = activeTurnID
        self.endedTurnID = endedTurnID
        self.previousEndedTurnID = previousEndedTurnID
        self.hasTurnActivityEvidence = hasTurnActivityEvidence
        self.nativeThreadStatus = nativeThreadStatus
        self.liveApprovals = Array(liveApprovals.prefix(200))
    }
}

/// Read-only evidence for a currently waiting native Codex turn.
public protocol CodexNativeWaitingObserving: Sendable {
    func nativeWaitingOccurrence(threadID: String) async throws -> CodexNativeWaitingOccurrence?
    func nativeWaitingSnapshot(threadID: String) async throws -> CodexNativeWaitingSnapshot
}

/// Replies directly to a live Codex approval server request over the app-server protocol (TC#270).
public protocol CodexNativeApprovalAnswering: Sendable {
    func answerNativeApproval(
        threadID: String, occurrenceID: String, connectionID: String, allow: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
}

public extension CodexNativeWaitingObserving {
    func nativeWaitingSnapshot(threadID: String) async throws -> CodexNativeWaitingSnapshot {
        let pending = try await nativeWaitingOccurrence(threadID: threadID)
        return .init(threadID: threadID, pending: pending)
    }
}
