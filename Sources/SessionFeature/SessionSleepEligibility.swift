import CodexAPI
import Foundation

/// Local ownership is supplied by the existing composition, while native work stays authoritative.
public enum SessionSleepBlocker: String, Sendable, Hashable {
    case unknown
    case identityChanged
    case resumeUnavailable
    case activeGoal
    case activeTurn
    case backgroundWork
    case question
    case draft
    case focused
    case dispatch
    case reply
    case acknowledgement
    case ownerLease
    case schedulerLease
    case leadDuty
    case userStop
    case recentActivity
}

public struct SessionSleepLocalProtection: Sendable {
    public let blockers: Set<SessionSleepBlocker>
    /// All local draft/focus/question/dispatch/reply/ACK/owner/scheduler/user-stop sources were read.
    public let isComplete: Bool
    public let observedAt: Date
    public let lastActivityAt: Date?

    public init(
        blockers: Set<SessionSleepBlocker>, isComplete: Bool, observedAt: Date, lastActivityAt: Date?,
    ) {
        self.blockers = blockers
        self.isComplete = isComplete
        self.observedAt = observedAt
        self.lastActivityAt = lastActivityAt
    }
}

/// Stateless extension of the existing inactivity policy; owns no timer, preference or process.
public enum SessionSleepEligibility {
    /// The stage 3 default; the composition passes the user's configured rest interval.
    public static let defaultQuietPeriod: TimeInterval = 20 * 60

    public static func idleSince(anchor: SessionSleepAnchor, lastActivityAt: Date?) -> Date {
        max(anchor.completedAt, lastActivityAt ?? anchor.completedAt)
    }

    public static func blocker(
        anchor: SessionSleepAnchor, observation: CodexCLIObservation,
        local: SessionSleepLocalProtection, reason: SessionSleepReason,
        requestedReadAt: Date, now: Date = Date(), quietPeriod: TimeInterval = defaultQuietPeriod,
        ignoringWaitLoops: Bool = false,
    ) -> SessionSleepBlocker? {
        guard anchor.isValid, local.isComplete, requestedReadAt <= local.observedAt, local.observedAt <= now,
              now.timeIntervalSince(local.observedAt) <= 5 else { return .unknown }
        // User stop remains a separate, stronger fence; sleeping never releases it.
        if local.blockers.contains(.userStop) {
            return .userStop
        }
        if let blocker = local.blockers.sorted(by: { $0.rawValue < $1.rawValue }).first {
            return blocker
        }
        if let blocker = nativeBlocker(
            anchor, observation: observation, requestedReadAt: requestedReadAt, now: now,
            ignoringWaitLoops: ignoringWaitLoops,
        ) {
            return blocker
        }
        let since = idleSince(anchor: anchor, lastActivityAt: local.lastActivityAt)
        guard since <= now else { return .unknown }
        return reason == .inactivity && now.timeIntervalSince(since) < quietPeriod ? .recentActivity : nil
    }

    private static func nativeBlocker(
        _ anchor: SessionSleepAnchor, observation: CodexCLIObservation, requestedReadAt: Date, now: Date,
        ignoringWaitLoops: Bool,
    ) -> SessionSleepBlocker? {
        guard let work = observation.nativeWork,
              work.matches(
                  accountID: anchor.reference.accountID,
                  historyAccountID: anchor.reference.effectiveHistoryAccountID,
                  threadID: anchor.reference.threadID ?? "", runtimeIdentifier: anchor.runtimeIdentifier,
              ) else { return .identityChanged }
        guard observation.goalReadStartedAt >= requestedReadAt, work.readStartedAt >= requestedReadAt,
              work.isFresh(now: now, maximumAge: 5), work.goalWasRead else { return .unknown }
        if work.goal?.state == .active {
            return .activeGoal
        }
        guard work.goal.map(SessionSleepAnchor.Goal.init) == anchor.goal,
              observation.goal.map(SessionSleepAnchor.Goal.init) == anchor.goal else { return .identityChanged }
        if observation.isWorking || work.isWorking == true || work.activeTurnID != nil {
            return .activeTurn
        }
        if let blocker = waitingBlocker(
            anchor,
            waiting: observation.waiting,
            requestedReadAt: requestedReadAt,
            now: now,
        ) {
            return blocker
        }
        guard work.hasEndedWork(now: now, ignoringWaitLoops: ignoringWaitLoops), let children = work.subagents,
              !children.hasMore,
              children.items.allSatisfy({ ["completed", "errored", "shutdown"].contains($0.status) }) else {
            return .backgroundWork
        }
        return nil
    }

    private static func waitingBlocker(
        _ anchor: SessionSleepAnchor, waiting: CodexNativeWaitingSnapshot?, requestedReadAt: Date, now: Date,
    ) -> SessionSleepBlocker? {
        guard let waiting, waiting.threadID == anchor.reference.threadID,
              waiting.hasTurnActivityEvidence, waiting.capturedAt >= requestedReadAt,
              waiting.capturedAt <= now, waiting.endedTurnID == anchor.completedTurnID else { return .unknown }
        if waiting.activeTurnID != nil {
            return .activeTurn
        }
        let resolved = Set(waiting.resolvedLiveAsyncOccurrenceIDs + waiting.closedLiveAsyncOccurrenceIDs)
        if waiting.pending != nil || !waiting.pendingAsyncQuestions.isEmpty
            || waiting.liveAsyncQuestions.contains(where: { !resolved.contains($0.occurrenceID) }) {
            return .question
        }
        return nil
    }
}
