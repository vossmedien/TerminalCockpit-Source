import Foundation

/// Follows Claude Code's `/goal` notices in a transcript: set, still active after a failure,
/// paused for the usage limit, achieved; and whether the last turn ended without work.
struct GoalMarkers {
    var active = false
    /// Whether any goal notice appeared at all; a tail without one says nothing about the goal.
    var seen = false
    var usageLimited = false
    var creditRefused = false
    var creditRefusedAt: Date?
    /// The subscription refusal with the user channel message it answered (TC#165).
    var subscription = SubscriptionRefusalTracker()
    /// When the limit Claude last reported resets (`ClaudeUsageLimitNotice`).
    var limitResetsAt: Date?
    var endedWithoutWork = false
    /// Claude ended the loop because its runtime failed, not because the user cancelled the goal.
    var interrupted = false
    /// The goal's wording as Claude's check last quoted it.
    var condition: String?
    /// The wording of the goal last ended by `/goal clear` (not by a runtime failure).
    var clearedCondition: String?
    /// The rounds Claude's goal check started, to tell work from waiting.
    var loop = GoalLoopTracker()
    /// A question dialog waiting in the terminal, which also stops the goal from going on.
    var question = PendingQuestionTracker()
    /// Background shells and monitors without an end notice.
    var background = BackgroundTaskTracker()
    /// When the current goal was last set (its notice or setup record).
    var setAt: Date?
    /// The wording of the goal Claude's check last found met.
    var metCondition: String?
    /// When Claude's check last found its goal met.
    var metAt: Date?
    /// When Claude last wrote a record of its own, not a synthetic reply.
    var lastWorkAt: Date?
    /// Where the running turn stands, for whether Claude works right now.
    var turn = TurnMarkers()
    /// The prompts entered at the input line.
    var prompts = PromptTracker()
    /// Whether the Cockpit's MCP server is connected.
    var tools = CockpitToolsConnectionTracker()

    mutating func observe(_ record: [String: Any], date: Date? = nil) {
        loop.observe(record, date: date)
        turn.observe(record, date: date)
        question.observe(record, date: date)
        background.observe(record, date: date)
        prompts.observe(record, date: date)
        tools.observe(record, date: date)
        subscription.observe(record, date: date)
        let text = Self.text(of: record)
        switch record["type"] as? String {
        case "user":
            let isMeta = record["isMeta"] as? Bool == true && ClaudePeerTranscript.userMessage(of: record) == nil
            observeUserRecord(text, isMeta: isMeta, date: date)
        case "assistant":
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !Self.isSynthetic(record) {
                lastWorkAt = date ?? lastWorkAt
                // Claude works again, so the limit it hit has reset.
                usageLimited = false
                creditRefused = false
            } else if ClaudeUsageLimitNotice.isCreditRefusal(trimmed) {
                creditRefused = true
                creditRefusedAt = date
            }
            endedWithoutWork = trimmed.hasPrefix("API Error") || trimmed == "No response requested."
            // Every limit stops the turn (session, week, Opus, Sonnet, Fable, fast). The week ends a
            // goal Claude ran, which resumes after the reset (`isGoalPaused`); without a goal nothing
            // resumes. A session limit only pauses the goal ("Goal paused · usage limit reached").
            if ClaudeUsageLimitNotice.isLimitReply(trimmed, synthetic: Self.isSynthetic(record)) {
                noteLimit(trimmed, date: date)
                if ["weekly limit", "usage limit"].contains(where: { trimmed.hasPrefix("You've hit your \($0)") }) {
                    interrupted = interrupted || active
                    active = false
                }
            }
        case "system": observeSystem(text, date: date)
        case "attachment":
            let attachment = record["attachment"] as? [String: Any]
            if attachment?["type"] as? String == "goal_status", attachment?["sentinel"] as? Bool == true {
                setAt = date ?? setAt
            }
            observeGoalStatus(attachment, date: date)
        default: break
        }
    }

    private mutating func observeUser(_ text: String, isMeta: Bool) {
        if text.contains("Goal set:") || text.contains("Stop hook is now active") {
            active = true
            seen = true
            metCondition = nil
            clearedCondition = nil
            interrupted = false
        } else if text.contains(Self.noGoal) {
            noteNoGoal()
        } else if text.contains("Goal cleared") {
            active = false
            seen = true
            clearedCondition = condition ?? clearedCondition
            condition = nil
            metCondition = nil
            interrupted = false
        }
        if text.hasPrefix("<task-notification>"), text.contains("<status>stopped</status>") {
            // A background task ended with its Claude process (e.g. a restart): nothing
            // will report back, so the session waits for nothing.
            endedWithoutWork = true
        } else if !isMeta, !text.hasPrefix("<") {
            endedWithoutWork = false
            usageLimited = false
        }
    }

    /// Claude's own verdict after each turn: `met` true ends the goal; the sentinel written when
    /// a goal is set says nothing yet.
    private mutating func observeGoalStatus(_ attachment: [String: Any]?, date: Date?) {
        guard let attachment, attachment["type"] as? String == "goal_status",
              let met = attachment["met"] as? Bool
        else { return }
        seen = true
        if let text = attachment["condition"] as? String, !text.isEmpty {
            condition = text
        }
        // A sentinel is the setup record written with a goal; `met` is not a verdict there.
        // It may follow an older achieved goal, so it must also retire that old achievement.
        if attachment["sentinel"] as? Bool == true {
            metCondition = nil
            interrupted = false
            // A goal set while Claude works is queued: no "Goal set:" user record follows, only this
            // setup record (2.1.289, 05.10.2026). An open one counts as set. A met one is `/goal clear`
            // typed during a turn: no "Goal cleared" record follows, the goal is gone (EB32C6E7,
            // 25.10.2026: the loop ended at once, but the Cockpit kept the goal active and retyped it).
            if !met {
                active = true
                clearedCondition = nil
            } else if active {
                active = false
                clearedCondition = condition ?? clearedCondition
            }
        } else if met {
            metCondition = condition
            metAt = date ?? metAt
            active = false
            interrupted = false
        } else {
            active = true
            interrupted = false
        }
    }

    /// What `/goal clear` answers when the goal had already ended: the goal is gone either way.
    static let noGoal = "<local-command-stdout>No goal set"

    /// A goal Claude's check found met stays achieved: 1711 typed `/goal clear` after "Goal achieved"
    /// (bmos 1F9048, 26.10.2026), and its "No goal set" turned the finished worker back to "bereit".
    /// Any other goal ends as cleared.
    private mutating func noteNoGoal() {
        seen = true
        guard active || metCondition == nil else { return }
        active = false
        clearedCondition = condition ?? clearedCondition
        condition = nil
        metCondition = nil
        interrupted = false
    }

    /// A limit holds until Claude works again or it resets; a notice without a time of its own
    /// keeps the reset its reply named.
    private mutating func noteLimit(_ text: String, date: Date?) {
        let named = date.flatMap { ClaudeUsageLimitNotice.namedReset(in: text, writtenAt: $0) }
        limitResetsAt = named ?? (usageLimited ? limitResetsAt : nil)
            ?? ClaudeUsageLimitNotice.resetDate(of: text, writtenAt: date)
        usageLimited = true
    }

    private mutating func observeSystem(_ record: String, date: Date?) {
        // Claude Code 2.1.28x writes `/goal` answers as local-command records; the clear was missed
        // and kept nudging a goal that no longer existed (ConversationCopilot, 29.09.).
        let tag = "<local-command-stdout>"
        let text = record.hasPrefix(tag) ? String(record.dropFirst(tag.count)) : record
        if record.contains(Self.noGoal) {
            noteNoGoal()
        } else if text.hasPrefix("Goal set:") {
            active = true
            seen = true
            metCondition = nil
            clearedCondition = nil
            interrupted = false
        } else if text.hasPrefix("Goal still active") {
            active = true
            seen = true
            interrupted = false
        } else if text.hasPrefix("Goal achieved") {
            metCondition = active ? condition : metCondition
            active = false
            seen = true
        } else if text.hasPrefix("Goal cleared") {
            active = false
            metCondition = nil
            interrupted = text.localizedCaseInsensitiveContains("unrecoverable error")
            if !interrupted {
                clearedCondition = condition ?? clearedCondition
                condition = nil
            } else if clearedCondition == condition {
                // The met sentinel Claude writes just before this notice read as `/goal clear`; a goal ended
                // by refused credit is open work (17.11.2026: 2a9f6c31 handed it over as "cleared").
                clearedCondition = nil
            }
            seen = true
        } else if text.hasPrefix("Goal paused"), text.contains("usage limit") {
            noteLimit(text, date: date)
        } else if ClaudeUsageLimitNotice.isLimitNotice(text) {
            noteLimit(text, date: date)
        }
    }

    func apply(to transcript: inout ClaudeTranscript) {
        transcript.hasActiveGoal = active
        transcript.hasGoalNotice = seen
        transcript.usageLimitReported = usageLimited
        transcript.usageLimitResetsAt = usageLimited ? limitResetsAt : nil
        transcript.creditRefused = creditRefused
        transcript.creditRefusedAt = creditRefused ? creditRefusedAt : nil
        transcript.subscriptionRefusal = subscription.refusal
        transcript.endedWithoutWork = endedWithoutWork
        transcript.goalCondition = active || interrupted ? condition : nil
        transcript.achievedGoal = active ? nil : metCondition
        transcript.clearedGoal = active ? nil : clearedCondition
        transcript.pendingQuestion = question.text
        transcript.pendingQuestionToolUseID = question.toolUseID
        transcript.pendingDialog = question.outline
        transcript.dialogAnsweredAt = question.answeredAt
        transcript.prompts = prompts.prompts
        transcript.backgroundTaskStarts = Array(background.open.values)
        transcript.subagentStarts = Array(background.agents.values)
        transcript.lastWorkAt = lastWorkAt
        transcript.goalSetAt = active ? setAt : nil
        transcript.lastTurnRecordAt = turn.lastTurnRecordAt
        transcript.turnEndedAt = turn.turnEndedAt
        transcript.pendingToolUseAt = turn.pendingToolUseAt
        transcript.goalRounds = loop.publicRounds
        transcript.goalInputAt = loop.lastInputAt
        transcript.cockpitToolsDisconnectedAt = tools.disconnectedAt
    }
}

extension GoalMarkers {
    static func text(of record: [String: Any]) -> String {
        if let content = record["content"] as? String {
            return content
        }
        let content = (record["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            return text
        }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}

extension GoalMarkers {
    /// A reply the CLI wrote itself (a limit, an API error), not the model.
    static func isSynthetic(_ record: [String: Any]) -> Bool {
        (record["message"] as? [String: Any])?["model"] as? String == "<synthetic>"
    }
}

extension GoalMarkers {
    private mutating func observeUserRecord(_ text: String, isMeta: Bool, date: Date?) {
        if text.contains("Goal set:") || text.contains("Stop hook is now active") {
            // Claude may write the setup record after the verdict that ended that goal, with its
            // earlier time (AE8B5C, 25.10.2026): it does not set the goal again, and the Cockpit's
            // `/goal clear` then only got "No goal set".
            if let date, let metAt, date < metAt {
                return
            }
            setAt = date ?? setAt
        }
        observeUser(text, isMeta: isMeta)
    }
}
