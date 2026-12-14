import Foundation

/// A Claude `/goal` that was still open when the session's process ended: neither met, cleared,
/// paused by Claude, capped after its checks, looping on a wait nor held by a usage limit. Read
/// from the transcript before a restart or reopen starts the next process (17.10.2026: a global
/// stop ended 43 tiles, and their reopen continued none of the 21 open goals).
public struct ClaudeInterruptedGoal: Equatable, Sendable {
    /// The goal's wording as Claude's goal check quoted it, when known.
    public let condition: String?
    /// The transcript's last activity of the ended process.
    public let interruptedAt: Date

    public init(condition: String?, interruptedAt: Date) {
        self.condition = condition
        self.interruptedAt = interruptedAt
    }

    public init?(transcript: ClaudeTranscript, now: Date = Date()) {
        guard transcript.hasActiveGoal, !transcript.isGoalPaused, !transcript.isGoalCheckCapped,
              transcript.goalLoop == nil, !transcript.isUsageLimited(at: now),
              let interruptedAt = transcript.lastActivity ?? transcript.modifiedAt else { return nil }
        self.init(condition: transcript.goalCondition, interruptedAt: interruptedAt)
    }

    /// The one notice the new process receives: when it was interrupted and to check before going on.
    public func note(timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.timeZone = timeZone
        formatter.dateFormat = "dd.MM. 'um' HH:mm"
        var text = "Die Sitzung wurde am \(formatter.string(from: interruptedAt)) unterbrochen "
            + "(App-Neustart oder Stopp) und neu geöffnet. Zustand zuerst prüfen: Arbeitsverzeichnis, Git, "
            + "laufende Übertragungen sowie Hintergrundaufgaben, die mit dem Prozess beendet wurden. "
            + "Danach am aktiven Ziel weiterarbeiten."
        if let condition = condition?.trimmingCharacters(in: .whitespacesAndNewlines), !condition.isEmpty {
            text += " Ziel: " + String(condition.prefix(300))
        }
        return text
    }
}

/// What a restarted or reopened Claude tile receives, at most one message per interruption.
public enum ClaudeRestartContinuation: Equatable, Sendable {
    case none
    /// The generic "go on" for a turn that was running when the app quit.
    case continueTurn
    /// The interrupted goal goes on once, with its note.
    case continueGoal(ClaudeInterruptedGoal)

    /// A reattached process still runs its own turn. A goal the user or the loop pause holds stays
    /// held, and a lead's role is no goal (finding 10). The same interruption never continues twice.
    public static func decide(
        goal: ClaudeInterruptedGoal?, goalHeld: Bool, isProjectLead: Bool, reattached: Bool,
        turnClaimed: Bool, wasWorking: Bool, lastContinuedAt: Date?,
    ) -> Self {
        guard !reattached, !goalHeld else { return .none }
        if let goal, !isProjectLead {
            return lastContinuedAt == goal.interruptedAt ? .none : .continueGoal(goal)
        }
        return turnClaimed && wasWorking ? .continueTurn : .none
    }
}
