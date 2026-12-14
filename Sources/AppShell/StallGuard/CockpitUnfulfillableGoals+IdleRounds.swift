import ClaudeCLIAdapter
import Foundation

extension CockpitUnfulfillableGoals {
    static let idleRounds = 3
    static let idleWindow: TimeInterval = 3 * 60

    /// Idle rounds pause only a worker whose lead takes the question: a goal of the user's own keeps the loop
    /// rules, whose card quotes what the session waits for.
    static func pausesIdleRounds(_ cause: Cause, hasLead: Bool) -> Bool {
        if case .idleRounds = cause {
            return hasLead
        }
        return true
    }

    /// The first of the latest `idleRounds` answered rounds when none of them called a tool, nor the open one
    /// so far, within `idleWindow`. Background work the session waits for, a shell or a subagent, keeps them
    /// work; a "No response requested." round has no reply and breaks the row. Only rounds after the latest
    /// message count: a note's answer may start new work. A loop the transcript rules already see keeps their
    /// wait, which quotes the session's own words (a "⛔" asking the user for an approval gets the user's card).
    static func idleSince(
        _ closed: ArraySlice<ClaudeGoalRound>, open: ClaudeGoalRound?, after input: Date?, transcript: ClaudeTranscript,
    ) -> Date? {
        let quiet = closed.filter { $0.start > (input ?? .distantPast) }.suffix(idleRounds)
        guard transcript.goalLoop == nil, transcript.backgroundTaskStarts.isEmpty, transcript.subagentStarts.isEmpty,
              open?.tools == 0,
              quiet.count == idleRounds, let first = quiet.first, let latest = quiet.last,
              latest.start.timeIntervalSince(first.start) <= idleWindow,
              quiet.allSatisfy({ $0.tools == 0 && !$0.reply.isEmpty })
        else { return nil }
        return first.start
    }
}
