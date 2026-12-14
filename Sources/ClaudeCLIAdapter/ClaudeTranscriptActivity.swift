import Foundation

/// Follows the records of a turn: when its conversation last moved, which tool calls wait for their
/// result, and when a turn last ended. Metadata Claude appends after a turn or on `--resume`
/// (titles, cost, the last prompt, notices) is no part of a turn.
struct TurnMarkers {
    var lastTurnRecordAt: Date?
    var turnEndedAt: Date?
    /// Tool calls without a result, by id; a question dialog waits for the user, not for work.
    private var pending: [String: Date] = [:]

    var pendingToolUseAt: Date? {
        pending.values.max()
    }

    mutating func observe(_ record: [String: Any], date: Date?) {
        let message = record["message"] as? [String: Any]
        let blocks = message?["content"] as? [[String: Any]] ?? []
        switch record["type"] as? String {
        case "assistant" where message?["model"] as? String != "<synthetic>":
            lastTurnRecordAt = date ?? lastTurnRecordAt
            for block in blocks where block["type"] as? String == "tool_use"
                && block["name"] as? String != "AskUserQuestion" {
                if let id = block["id"] as? String, let date {
                    pending[id] = date
                }
            }
            if message?["stop_reason"] as? String == "end_turn" {
                endTurn(at: date)
            }
        case "user" where ClaudePeerTranscript.userMessage(of: record) != nil || (
            record["isMeta"] as? Bool != true
                && record["isCompactSummary"] as? Bool != true
                && record["isVisibleInTranscriptOnly"] as? Bool != true
        ):
            let text = message?["content"] as? String
            // Background notices and local commands arrive as text in angle brackets; none continues a turn.
            guard text.map({ !$0.hasPrefix("<") }) ?? !blocks.isEmpty else { return }
            lastTurnRecordAt = date ?? lastTurnRecordAt
            for block in blocks where block["type"] as? String == "tool_result" {
                (block["tool_use_id"] as? String).map { pending[$0] = nil }
            }
            let texts = [text].compactMap(\.self) + blocks.compactMap { $0["text"] as? String }
            if texts.contains(where: { $0.contains("[Request interrupted") }) {
                pending.removeAll()
                // No goal check follows an interruption; the tile rests at once (327E3832, 31.10.2026:
                // idle for 20 minutes while `/goal clear` gave up on the 90 s goal-check window).
                turnEndedAt = nil
            }
        case "system" where record["subtype"] as? String == "turn_duration":
            endTurn(at: date)
        default:
            break
        }
    }

    private mutating func endTurn(at date: Date?) {
        turnEndedAt = date ?? turnEndedAt
        pending.removeAll()
    }
}

public extension ClaudeTranscript {
    /// A turn stays "working" this long after its last write without a pending tool call.
    static let midTurnSilence: TimeInterval = 600
    /// A foreground tool call (a build, a test run, an Agent) counts as work at most this long.
    static let toolCallLimit: TimeInterval = 2 * 3600
    /// After a turn of an open goal, Claude's goal check may start the next one within this window.
    static let goalCheckWindow: TimeInterval = 90
    /// Without any record of the turn in reach, a write within this window still counts as work.
    static let unreadTurnWindow: TimeInterval = 90

    /// Whether a turn runs, by the records alone: writing to the file after a turn ended (titles,
    /// cost, a resume notice) is no work. A turn whose last record is older than the process was
    /// cut off by a restart and never continues. Only when no record of the turn could be read
    /// (`isTurnOutOfReach`) does a recent write decide.
    func isActive(now: Date = Date(), processStart: Date? = nil) -> Bool {
        if isTurnOutOfReach, let modifiedAt {
            let sinceStart = processStart.map { modifiedAt >= $0 } ?? true
            return sinceStart && now.timeIntervalSince(modifiedAt) < Self.unreadTurnWindow
        }
        guard isWorking else { return isBetweenGoalTurns(now: now) }
        if let processStart, let last = lastTurnRecordAt, last < processStart {
            return false
        }
        if let written = [modifiedAt, lastTurnRecordAt].compactMap(\.self).max(),
           now.timeIntervalSince(written) < Self.midTurnSilence {
            return true
        }
        return pendingToolUseAt.map { now.timeIntervalSince($0) < Self.toolCallLimit } ?? false
    }

    private func isBetweenGoalTurns(now: Date) -> Bool {
        guard hasActiveGoal, !isGoalPaused, !isUsageLimited(at: now), let turnEndedAt else { return false }
        return now.timeIntervalSince(turnEndedAt) < Self.goalCheckWindow
    }
}

extension ClaudeTranscript {
    /// The read part holds neither a record that moved the turn nor its end.
    var lacksTurnRecord: Bool {
        lastTurnRecordAt == nil && turnEndedAt == nil
    }
}
