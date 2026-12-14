import Foundation

/// What a Claude Code session wrote to its transcript, reduced to what supervision needs: the
/// visible conversation and whether a turn is still running.
public struct ClaudeTranscript: Equatable, Sendable {
    /// Changes whenever the session wrote anything.
    public let revision: String
    public let messages: [Message]
    public let isWorking: Bool
    public let lastActivity: Date?
    /// Claude paused its `/goal` (e.g. after the API was unreachable) and waits for a message.
    public var isGoalPaused = false
    /// A `/goal` was set and neither achieved nor cleared since.
    public var hasActiveGoal = false
    /// The read part held a goal notice; without one `hasActiveGoal` is unknown, not false.
    public var hasGoalNotice = false
    /// A usage limit Claude reported holds the session: Claude did no work since, and the reset
    /// has not passed. Claude continues by itself then.
    public var isUsageLimited: Bool {
        get { isUsageLimited(at: Date()) }
        set {
            usageLimitReported = newValue
            usageLimitResetsAt = nil
        }
    }

    /// The provider refused the last turns for lack of credit and Claude did no work since.
    public var creditRefused = false
    /// When that refusal was written; nil for a record without a date. The account-level proof keeps it.
    public var creditRefusedAt: Date?
    /// Claude Code may not use the account's subscription (payment past due) and did no work since (TC#165).
    public var subscriptionRefusal: SubscriptionRefusal?
    /// Claude reported a usage limit and did no work since.
    var usageLimitReported = false
    /// When that limit resets, as Claude named it or at the latest when its window ends; nil when
    /// unknown (a record without a date), which holds until Claude works again.
    public var usageLimitResetsAt: Date?

    public func isUsageLimited(at now: Date) -> Bool {
        usageLimitReported && (usageLimitResetsAt.map { $0 > now } ?? true)
    }

    /// The last turn ended on a lost connection or with nothing to do, not with finished work.
    public var endedWithoutWork = false
    /// The open goal's wording, when Claude's goal check quoted it.
    public var goalCondition: String?
    /// The goal keeps restarting turns that only wait (see `ClaudeGoalLoop`); `nil` otherwise.
    public var goalLoop: ClaudeGoalLoop?
    /// Claude paused the goal itself because its checks kept finding it unmet in one turn.
    public var isGoalCheckCapped = false
    /// The goal check's latest rounds since the last message to the session, and when that message came.
    public var goalRounds: [ClaudeGoalRound] = []
    public var goalInputAt: Date?
    /// When Claude named the Cockpit's MCP server lost; nil while connected (`CockpitToolsConnectionTracker`).
    public var cockpitToolsDisconnectedAt: Date?
    /// A question dialog open in the terminal (Claude's `AskUserQuestion`), with its options.
    public var pendingQuestion: String?
    /// The native `AskUserQuestion` tool-use ID while its dialog remains open.
    public var pendingQuestionToolUseID: String?
    /// The same dialog's steps with headers and option descriptions.
    public var pendingDialog: ClaudeDialogOutline?
    /// When the user last answered or dismissed such a dialog; its answer is no text message.
    public var dialogAnsweredAt: Date?
    /// The newest prompts entered at the input line, oldest first (`Prompt`).
    public var prompts: [Prompt] = []
    /// The goal Claude's check found met, as long as no new goal runs.
    public var achievedGoal: String?
    /// The goal `/goal clear` ended, as long as no new goal runs: the Cockpit must not set it again.
    public var clearedGoal: String?
    /// When each background shell or monitor without an end notice started.
    public var backgroundTaskStarts: [Date] = []
    /// When each background subagent without an end notice started.
    public var subagentStarts: [Date] = []
    /// When Claude last wrote a record of its own; Claude Code's synthetic replies ("No response
    /// requested." to a background notice, an API error) are no work.
    public var lastWorkAt: Date?
    /// When the active goal was set; nil without one or when the read tail does not reach its notice.
    public var goalSetAt: Date?
    /// When the transcript file last changed; Claude writes to it continuously while it works,
    /// including tool progress the parsed records do not show, and after a turn (metadata).
    public var modifiedAt: Date?
    /// When the conversation last moved: a prompt, a reply of Claude's own or a tool result.
    public var lastTurnRecordAt: Date?
    /// When the last turn ended (`end_turn` or `turn_duration`).
    public var turnEndedAt: Date?
    /// The newest tool call of the running turn still without a result, e.g. a long build.
    public var pendingToolUseAt: Date?
    /// The read part holds no record of the turn: its newest line was too big to read (a screenshot's
    /// tool result, a pasted image), so where the turn stands is unknown.
    public var isTurnOutOfReach = false
    public var isTailTruncated = false
    var nativeTurnEvents: [NativeTurnEvent] = []
}

public extension ClaudeTranscript {
    /// Reads the newest part of the transcript file; `nil` when the session has none yet.
    static func read(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?, tailBytes: Int = 1_500_000,
    ) -> ClaudeTranscript? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modifiedAt = attributes?[.modificationDate] as? Date
        let fileSize = (attributes?[.size] as? NSNumber)?.uint64Value
        // A file within the tail reads the same for every tail size; one entry serves all callers.
        let key = ReadCache.Key(
            path: url.path, tailBytes: fileSize.map { $0 <= UInt64(tailBytes) } == true ? 0 : tailBytes,
        )
        if let fileSize, let cached = ReadCache.shared.value(for: key, size: fileSize, modifiedAt: modifiedAt) {
            return cached
        }
        // Several pollers miss together when Claude wrote; one parses, the others wait for its entry.
        return ReadCache.flight(for: url.path).withLock {
            if let fileSize, let cached = ReadCache.shared.value(for: key, size: fileSize, modifiedAt: modifiedAt) {
                return cached
            }
            if let fileSize, let continued = continuedRead(
                url, key: key, fileSize: fileSize, modifiedAt: modifiedAt, tailBytes: tailBytes,
            ) {
                return continued
            }
            return uncachedRead(url, key: key, fileSize: fileSize, modifiedAt: modifiedAt, tailBytes: tailBytes)
        }
    }

    private static func uncachedRead(
        _ url: URL, key: ReadCache.Key, fileSize: UInt64?, modifiedAt: Date?, tailBytes: Int,
    ) -> ClaudeTranscript? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard let first = tail(of: handle, path: url.path, size: size, bytes: tailBytes) else { return nil }
        var transcript = first.transcript
        // A newest line bigger than the tail leaves no record of the turn in it; one wider read finds
        // the turn behind it, so a turn is not read as ended while Claude takes a screenshot's result.
        var read = tailBytes
        if transcript.lacksTurnRecord, size > UInt64(read), read < oversizedLineTailBytes {
            read = oversizedLineTailBytes
            transcript = tail(of: handle, path: url.path, size: size, bytes: read)?.transcript ?? transcript
        }
        transcript.isTurnOutOfReach = transcript.lacksTurnRecord && size > UInt64(read)
        transcript.isTailTruncated = size > UInt64(read)
        transcript.modifiedAt = modifiedAt
        // Full-history reads (tens of MB) stay out of the cache; the pollers read small tails.
        if fileSize == size, tailBytes <= ReadCache.maximumTailBytes {
            // Only a read of exactly the asked tail can be continued by its appended lines.
            ReadCache.shared.store(
                transcript, for: key, size: size, modifiedAt: modifiedAt, cost: Int(min(size, UInt64(read))),
                checkpoint: read == tailBytes ? first.checkpoint(descriptor: handle.fileDescriptor) : nil,
            )
        }
        return transcript
    }

    /// Wide enough for the biggest lines Claude writes (screenshots about 1.4 MB, 09/2026).
    static let oversizedLineTailBytes = 4_000_000

    private static func tail(of handle: FileHandle, path: String, size: UInt64, bytes: Int) -> TailRead? {
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        // Full-history reads stay out of the line memo like they stay out of the read cache.
        guard bytes <= oversizedLineTailBytes else {
            return TailRead(transcript: parse(data, revision: "\(size)"), start: start, data: data, complete: nil)
        }
        // The complete lines' fold is kept apart from the unterminated last line, which may still grow.
        let complete = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        var fold = Fold()
        ReadCache.visitRecords(in: data.prefix(complete), path: path, start: start) { fold.observe($0) }
        var current = fold
        ReadCache.visitRecords(in: data.dropFirst(complete), path: nil, start: 0) { current.observe($0) }
        ReadCache.lines.finishRead(path: path, start: start)
        return TailRead(
            transcript: current.transcript(revision: "\(size)"), start: start, data: data, complete: (complete, fold),
        )
    }

    static func parse(_ data: Data, revision: String) -> ClaudeTranscript {
        parse(revision: revision) { ReadCache.visitRecords(in: data, path: nil, start: 0, $0) }
    }

    /// Folds the records of the read part, oldest first; lines that are no JSON object are absent.
    private static func parse(
        revision: String, records: (([String: Any]) -> Void) -> Void,
    ) -> ClaudeTranscript {
        var fold = Fold()
        var fallbackCondition: String?
        records { record in
            fold.observe(record)
            observeFallbackGoalCondition(record, condition: &fallbackCondition)
        }
        var transcript = fold.transcript(revision: revision)
        if transcript.hasActiveGoal, transcript.goalCondition == nil {
            transcript.goalCondition = fallbackCondition
        }
        return transcript
    }

    internal static func observe(
        _ record: [String: Any], date: Date?, messages: inout [Message], isWorking: inout Bool,
        goalPaused: inout Bool, nativeTurnEvents: inout [NativeTurnEvent],
    ) {
        let channelText = ClaudePeerTranscript.userMessage(of: record)
        let turnID = channelText == nil ? record["uuid"] as? String
            : ClaudePeerTranscript.messageID(of: record).map(ClaudePeerTranscript.turnID)
        switch record["type"] as? String {
        case "user":
            guard channelText != nil || !isSyntheticUserRecord(record) else { return }
            let text = channelText ?? userText(record)
            nativeTurnEvents.append(.user(recordID: turnID, date: date, isPrompt: text != nil))
            guard let text else { return }
            messages.append(.init(role: .user, text: text, date: date, recordID: record["uuid"] as? String))
            isWorking = !text.contains("[Request interrupted")
        case "assistant":
            let message = record["message"] as? [String: Any]
            let endsTurn = message?["stop_reason"] as? String == "end_turn"
            let entry = assistantMessage(record, date: date, endsTurn: endsTurn)
            nativeTurnEvents.append(.assistant(
                recordID: record["uuid"] as? String, text: entry?.text, date: date,
                endsTurn: endsTurn, isSynthetic: message?["model"] as? String == "<synthetic>",
            ))
            if let entry {
                messages.append(entry)
            }
            isWorking = message?["model"] as? String == "<synthetic>" ? isWorking : !endsTurn
        case "attachment" where (record["attachment"] as? [String: Any])?["type"] as? String == "queued_command":
            nativeTurnEvents.append(.queuedPrompt(recordID: turnID))
            if let channelText {
                messages.append(.init(role: .user, text: channelText, date: date, recordID: record["uuid"] as? String))
            }
        case "system" where record["subtype"] as? String == "turn_duration":
            nativeTurnEvents.append(.turnDuration(date: date))
            isWorking = false
        // `/goal clear` is no user turn: the pause before it must not outlive the goal (F7E52D67, 19.11.2026).
        case "system" where record["content"] is String:
            let content = record["content"] as? String ?? ""
            goalPaused = content.hasPrefix("Goal paused")
                || goalPaused && !content.contains("<local-command-stdout>Goal cleared")
        default:
            return
        }
    }

    private static func isSyntheticUserRecord(_ record: [String: Any]) -> Bool {
        record["isMeta"] as? Bool == true
            || record["isCompactSummary"] as? Bool == true
            || record["isVisibleInTranscriptOnly"] as? Bool == true
    }

    private static func assistantMessage(_ record: [String: Any], date: Date?, endsTurn: Bool) -> Message? {
        let message = record["message"] as? [String: Any]
        guard let text = blockText(message?["content"], type: "text") else { return nil }
        return .init(
            role: .assistant, text: text, date: date, recordID: record["uuid"] as? String, endsTurn: endsTurn,
        )
    }

    internal mutating func apply(_ goal: GoalMarkers) {
        goal.apply(to: &self)
        isGoalCheckCapped = isGoalPaused && goal.loop.capped
        // A goal notice older than the read tail is absent, not evidence that no goal runs. Recent
        // goal-check rounds are still enough to recognize a loop; a notice inside the tail (set,
        // met, cleared) decides otherwise.
        goalLoop = hasActiveGoal || isGoalCheckCapped || !hasGoalNotice ? goal.loop.loop : nil
    }

    private static func userText(_ record: [String: Any]) -> String? {
        let content = (record["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            return text.hasPrefix("<") ? nil : text
        }
        return blockText(content, type: "text")
    }

    private static func blockText(_ content: Any?, type: String) -> String? {
        let text = (content as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == type }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    internal static func date(_ text: String) -> Date? {
        ClaudeTranscriptDate.parse(text)
    }
}
