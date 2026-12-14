import Foundation

public extension ClaudeTranscript {
    /// Destructive lifecycle evidence cannot use activity timeouts or a partial transcript tail.
    /// The caller must also renew hook, process/account identity, draft and all local owner fences.
    /// `waits` names running tasks the caller does not count as work (a project lead's waiting
    /// loops). The tail's own open starts carry no ids, so they may at most number the waiting tasks
    /// of the full scan; any other running task still refuses. With `openSince` (the current process
    /// start) only starts of that process count: a resumed process no longer runs the loops it lost.
    func confirmedSleepCompletion(
        backgroundWork: [ClaudeBackgroundTask]?, waits: (ClaudeBackgroundTask) -> Bool = { _ in false },
        openSince: Date? = nil, now: Date = Date(),
    ) -> Date? {
        let waiting = backgroundWork?.filter { $0.isRunning && waits($0) }.count ?? 0
        let open = openSince.map { runningBackgroundTasks(since: $0) } ?? backgroundTaskStarts.count
        guard !isTailTruncated, !isTurnOutOfReach, !isWorking,
              !hasActiveGoal, !isUsageLimited(at: now), !endedWithoutWork,
              pendingQuestion == nil, pendingDialog == nil, pendingQuestionToolUseID == nil,
              pendingToolUseAt == nil, open <= waiting, subagentStarts.isEmpty,
              let backgroundWork, backgroundWork.allSatisfy({ !$0.isRunning || waits($0) }),
              let ended = turnEndedAt, ended <= now,
              lastTurnRecordAt.map({ $0 <= ended }) == true else { return nil }
        return ended
    }
}
