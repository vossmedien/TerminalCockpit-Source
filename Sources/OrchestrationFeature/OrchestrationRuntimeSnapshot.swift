import CoreDomain
import Foundation

public struct OrchestrationRuntimeSnapshot: Equatable, Sendable {
    public let identity: OrchestrationSessionIdentity
    public let revision: String
    public let activeTurnID: String?
    /// Whether the original backend read native turns for this snapshot.
    public let turnListRead: Bool
    /// False identifies known gaps in the message context; nil means the adapter did not report coverage.
    public var itemCoverageComplete: Bool?
    public let backgroundWork: SessionBackgroundWork?
    public let status: String
    public let goal: String?
    public let goalStatus: String?
    /// Start of the native Goal read, separate from the later completed snapshot time.
    public let goalReadStartedAt: Date?
    public let recentMessages: [String]
    public let capturedAt: Date
    public let configuredModel: OrchestrationModelSelection?
    public let configuredProvider: String?
    public let subagents: OrchestrationSubagentCollection?
    public let instructionSources: [String]
    public let nativeGoalUsage: OrchestrationNativeGoalUsage?
    public let nativeGoalCreatedAt: Int64?
    /// Exact native request item/callback, never just the active turn or displayed words.
    public var questionOccurrenceID: String?
    /// Confirmed native request resolutions observed on this connection.
    public var resolvedQuestionOccurrenceIDs: [String] = []
    /// When the user last wrote to the session themself (`OrchestrationUserTurn`); nil when the read part shows none.
    public var lastUserTurnAt: Date?
    /// How many of `recentMessages` came before that turn; the rest show the session since.
    public var messagesBeforeUserTurn: Int?
    /// Native completed-turn metadata for scheduling assessment; not full progress or acceptance evidence.
    public var latestCompletedTurnID: String?
    /// Exact completed turn with complete progress evidence; repeated reads are not more loop rounds.
    public var lastCompletedTurnID: String?
    /// Immediate predecessor in the native turn listing; nil cannot prove consecutive loop rounds.
    public var previousTurnID: String?

    public init(
        identity: OrchestrationSessionIdentity, revision: String, activeTurnID: String?, turnListRead: Bool = false,
        backgroundWork: SessionBackgroundWork? = nil,
        status: String, goal: String?, goalStatus: String?, recentMessages: [String], capturedAt: Date,
        goalReadStartedAt: Date? = nil,
        configuredModel: OrchestrationModelSelection? = nil,
        configuredProvider: String? = nil,
        subagents: OrchestrationSubagentCollection? = nil,
        instructionSources: [String] = [],
        nativeGoalUsage: OrchestrationNativeGoalUsage? = nil,
        nativeGoalCreatedAt: Int64? = nil, itemCoverageComplete: Bool? = nil,
    ) {
        self.identity = identity
        self.revision = revision
        self.activeTurnID = activeTurnID
        self.turnListRead = turnListRead
        self.itemCoverageComplete = itemCoverageComplete
        self.backgroundWork = backgroundWork
        self.status = status
        self.goal = goal
        self.goalStatus = goalStatus
        self.goalReadStartedAt = goalReadStartedAt
        self.recentMessages = recentMessages
        self.capturedAt = capturedAt
        self.configuredModel = configuredModel
        self.configuredProvider = configuredProvider
        self.subagents = subagents
        self.instructionSources = instructionSources
        self.nativeGoalUsage = nativeGoalUsage
        self.nativeGoalCreatedAt = nativeGoalCreatedAt
    }
}
