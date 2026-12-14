import CoreDomain
import Foundation

/// Complete items of one original completed turn excluded tools and unknown item kinds.
/// The message ID binds this proof to visible output; lifecycle completion alone cannot supply it.
public struct CodexNativeCompletedTurnEvidence: Equatable, Sendable {
    public let turnID: String
    public let previousTurnID: String?
    public let messageID: String
    public let goal: CodexThreadGoalSnapshot

    public init(turnID: String, previousTurnID: String?, messageID: String, goal: CodexThreadGoalSnapshot) {
        self.turnID = turnID
        self.previousTurnID = previousTurnID
        self.messageID = messageID
        self.goal = goal
    }
}

/// Read-only evidence from one original account/history/thread connection. Missing catalogs
/// remain unknown; an idle child is still attached and must not be treated as ended.
public struct CodexNativeWorkSnapshot: Equatable, Sendable {
    public let accountID: AccountID
    public let historyAccountID: AccountID
    public let threadID: String
    public let source: String
    /// The actual terminal backend generation, verified by its owning composition.
    public let runtimeIdentifier: String?
    public let readStartedAt: Date
    public let capturedAt: Date
    public let activeTurnID: String?
    public let isWorking: Bool?
    public let subagents: OrchestrationSubagentCollection?
    /// Includes descendant agents and background terminals, not just direct children.
    public let backgroundWork: SessionBackgroundWork?
    public let goal: CodexThreadGoalSnapshot?
    public let goalWasRead: Bool
    public let completedTurnWithoutProgress: CodexNativeCompletedTurnEvidence?

    public init(
        accountID: AccountID, historyAccountID: AccountID, threadID: String, source: String,
        readStartedAt: Date, capturedAt: Date, activeTurnID: String?, isWorking: Bool?,
        subagents: OrchestrationSubagentCollection?, backgroundWork: SessionBackgroundWork?,
        goal: CodexThreadGoalSnapshot? = nil, goalWasRead: Bool = false,
        runtimeIdentifier: String? = nil,
        completedTurnWithoutProgress: CodexNativeCompletedTurnEvidence? = nil,
    ) {
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.threadID = threadID
        self.source = source
        self.runtimeIdentifier = runtimeIdentifier
        self.readStartedAt = readStartedAt
        self.capturedAt = capturedAt
        self.activeTurnID = activeTurnID
        self.isWorking = isWorking
        self.subagents = subagents
        self.backgroundWork = backgroundWork
        self.goal = goal
        self.goalWasRead = goalWasRead
        self.completedTurnWithoutProgress = completedTurnWithoutProgress
    }

    public func matches(accountID: AccountID, historyAccountID: AccountID, threadID: String) -> Bool {
        self.accountID == accountID && self.historyAccountID == historyAccountID && self.threadID == threadID
    }

    public func matches(
        accountID: AccountID, historyAccountID: AccountID, threadID: String, runtimeIdentifier: String,
    ) -> Bool {
        matches(accountID: accountID, historyAccountID: historyAccountID, threadID: threadID)
            && self.runtimeIdentifier == runtimeIdentifier && !runtimeIdentifier.isEmpty
    }

    public func isFresh(now: Date = Date(), maximumAge: TimeInterval = 90) -> Bool {
        readStartedAt <= capturedAt && capturedAt <= now && now.timeIntervalSince(readStartedAt) <= maximumAge
    }

    /// `ignoringWaitLoops`: running shells that only wait (a project lead's poll loop) count as ended.
    public func hasEndedWork(now: Date = Date(), ignoringWaitLoops: Bool = false) -> Bool {
        guard runtimeIdentifier?.isEmpty == false, isFresh(now: now), goalWasRead,
              goal?.state != .active, isWorking == false, activeTurnID == nil,
              let backgroundWork, !backgroundWork.isStale, !backgroundWork.hasMore,
              backgroundWork.capturedAt >= readStartedAt, backgroundWork.capturedAt <= capturedAt
        else { return false }
        return backgroundWork.items.allSatisfy { $0.hasEnded || ignoringWaitLoops && $0.isRunning && $0.isWaitLoop }
    }
}

public protocol CodexNativeWorkObserving: Sendable {
    func nativeWorkSnapshot(
        accountID: AccountID, historyAccountID: AccountID, threadID: String,
    ) async throws -> CodexNativeWorkSnapshot?
}
