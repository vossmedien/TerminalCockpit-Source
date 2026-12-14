import Foundation

/// A question dialog Claude shows in its terminal (its `AskUserQuestion` tool): open from the
/// tool call until its result or a new message from the user arrives.
struct PendingQuestionTracker {
    private(set) var toolUseID: String?
    private(set) var text: String?
    private(set) var outline: ClaudeDialogOutline?
    /// When the user last answered such a dialog, or dismissed it: a turn of their own.
    private(set) var answeredAt: Date?

    mutating func observe(_ record: [String: Any], date: Date? = nil) {
        let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        switch record["type"] as? String {
        case "assistant":
            for block in blocks where block["type"] as? String == "tool_use"
                && block["name"] as? String == "AskUserQuestion" {
                toolUseID = block["id"] as? String
                text = Self.describe(block["input"] as? [String: Any])
                outline = ClaudeDialogOutline.parse(block["input"] as? [String: Any])
            }
        case "user":
            let answered = blocks.contains { $0["tool_use_id"] as? String == toolUseID }
            let content = (record["message"] as? [String: Any])?["content"] as? String
            let typed = ClaudePeerTranscript.userMessage(of: record) != nil
                || (record["isMeta"] as? Bool != true && content.map { !$0.hasPrefix("<") } == true)
            if answered, toolUseID != nil {
                answeredAt = date ?? answeredAt
            }
            if answered || typed {
                toolUseID = nil
                text = nil
                outline = nil
            }
        default: break
        }
    }

    /// Each question with its options, as the user reads it in the terminal.
    static func describe(_ input: [String: Any]?) -> String? {
        let questions = input?["questions"] as? [[String: Any]] ?? []
        let lines = questions.compactMap { question -> String? in
            guard let text = question["question"] as? String else { return nil }
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
            return options.isEmpty ? text : text + "\n" + options.map { "• " + $0 }.joined(separator: "\n")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }
}

public extension ClaudeTranscript {
    /// The native record that ended the turn currently asking the user.
    var closingQuestionRecordID: String? {
        guard closingQuestion != nil else { return nil }
        return messages.last { $0.role == .assistant && $0.endsTurn }?.recordID
    }

    /// The turn ended on the reply convention's "❓ Entscheidung:" and nothing carries the session on
    /// by itself: no running turn, no goal that goes on. `nil` otherwise. Only the structured marker
    /// waits for the user (TC#142, ADR 0067): a "?" or a phrase in the prose took status reports for
    /// questions (6 of 12 cards of build 1993, 21.11.2026).
    var closingQuestion: String? {
        guard restsAfterTurn, !isWorking, let last = messages.last, last.role == .assistant, last.endsTurn
        else { return nil }
        let text = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let found = ReplyMarker.find(in: text), found.marker == .decision, !found.isInferred else { return nil }
        return text
    }

    /// The turn ended on a request in its prose ("?", "Sag Bescheid …") and nothing carries the session
    /// on: no question for "Wartet auf dich" (`closingQuestion`), but a session that may still wait, so
    /// nothing closes or deactivates it as finished (TC#142).
    var closingRequest: String? {
        restsAfterTurn ? turnEndRequest : nil
    }

    /// The last message of a finished turn no goal carries on, whatever it says: what a decision
    /// model judges for a question in any language.
    var finishedTurnText: String? {
        guard restsAfterTurn, !isWorking, let last = messages.last, last.role == .assistant, last.endsTurn
        else { return nil }
        let text = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// No goal, or Claude's goal check let the turn end: Claude writes `turn_duration` only then, a
    /// goal that goes on writes "Stop hook feedback" and the next reply instead (four days of
    /// transcripts, 13.10.2026: none of 1165 such turn ends went on). A project lead's goal stays open
    /// while it waits, so its questions to the user reached nobody (PS5ModBridge, 13.10.2026).
    private var restsAfterTurn: Bool {
        guard hasActiveGoal else { return true }
        if case .turnDuration = nativeTurnEvents.last {
            return true
        }
        return false
    }

    /// The last turn ended by handing a question or a decision to the user, whatever the goal.
    var turnEndRequest: String? {
        guard !isWorking, let last = messages.last, last.role == .assistant, last.endsTurn else { return nil }
        let text = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ClaudeDecisionRequest.asks(text) ? text : nil
    }
}

/// A question, or a request for a decision without a question mark ("Sag Bescheid, wenn ich …
/// angehen soll."), at the end of a finished turn.
public enum ClaudeDecisionRequest {
    public static func asks(_ text: String) -> Bool {
        // "❓ Entscheidung:" of the reply convention (ADR 0037) asks, whatever follows it.
        if text.hasSuffix("?") || ReplyMarker.find(in: text)?.marker == .decision {
            return true
        }
        let paragraphs = text.components(separatedBy: "\n\n")
        let last = (paragraphs.last ?? text).lowercased()
        // Work offered for the meantime ("Wenn du in der Zwischenzeit etwas tun möchtest: …
        // entscheiden, wer den Key hinterlegt") is the user's to take up; the turn waits for nothing.
        if meantime.contains(where: last.hasPrefix) {
            return false
        }
        // A phrase in a list item is an offer among findings ("- … Sag Bescheid, dann beauftrage ich
        // sie.", bmos 66ce99db, 26.10.2026), not the request the turn ends with.
        // A list headed for the reader ("Offen für dich:\n- Gib Bescheid, ob ich deploye.") still asks.
        let lines = last.split(separator: "\n")
        let addressed = lines.first { !isListItem($0) }
            .map { $0.range(of: #"\b(du|dich|dir)\b"#, options: .regularExpression) != nil } ?? false
        let prose = addressed ? last : lines.filter { !isListItem($0) }.joined(separator: "\n")
        return phrases.contains(where: prose.contains) || asksUser(unquoted(paragraphs.suffix(2)).lowercased())
    }

    private static func isListItem(_ line: Substring) -> Bool {
        line.trimmingCharacters(in: .whitespaces)
            .range(of: #"^([-*•]|\d+[.)])\s"#, options: .regularExpression) != nil
    }

    /// Without Markdown quotes: a question quoted in a report ("> Welche Datei möchtest du öffnen?") asks nobody.
    private static func unquoted(_ paragraphs: ArraySlice<String>) -> String {
        paragraphs.joined(separator: "\n\n").split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }.joined(separator: "\n")
    }

    /// A question to the user in the last two paragraphs, followed by steps or a remark ("Kämpfst du
    /// waffenlos?" and then "Danach Black Beard …", PS5ModBridge, 13.10.2026). A question without
    /// "du"/"you" (a rhetorical one in a report), a quoted one („… öffnen?“) or a URL's "?" is none.
    private static func asksUser(_ tail: String) -> Bool {
        var rest = tail[...]
        while let question = rest.range(of: #"[^.!?:\n]*\?(?=[\s*]|$)"#, options: .regularExpression) {
            if rest[question].range(of: #"\b(du|dich|dir|dein\w*|euch|you|your)\b"#, options: .regularExpression)
                != nil {
                return true
            }
            rest = rest[question.upperBound...]
        }
        return false
    }

    private static let meantime = [
        "wenn du in der zwischenzeit", "falls du in der zwischenzeit", "in der zwischenzeit kannst du",
        "if you want to do something in the meantime", "if you'd like to do something in the meantime",
        "in the meantime, you could", "in the meantime you could", "meanwhile, you could",
    ]

    /// "entscheide" alone also stood in a to-do ("entscheiden, wer …"); only a decision asked of
    /// the user counts.
    private static let phrases = [
        "sag bescheid", "gib bescheid", "sag mir", "soll ich", "möchtest du", "willst du",
        "wenn du willst", "wenn du möchtest", "entscheide du", "entscheide bitte", "bitte entscheide",
        "entscheide dich", "du entscheidest", "entscheidest du", "du entscheiden", "deine entscheidung",
        "let me know", "should i", "you decide", "please decide", "your decision", "up to you",
        "do you want", "want me to", "your call", "warte auf deine", "warte auf dich", "deine freigabe",
        "brauche deine", "waiting for your", "nenn mir", "magst du", "bis du dich meldest",
        "wenn du einverstanden bist",
    ]
}

/// Background shells, monitors and subagents Claude started and has not heard the end of: its
/// own "N shells still running". A process restart ends them without a notice, so each keeps its
/// start time for the caller to compare with the process start.
struct BackgroundTaskTracker {
    private(set) var open: [String: Date] = [:]
    /// Subagents launched with `run_in_background`; they report back like shells do.
    private(set) var agents: [String: Date] = [:]
    private static let ended = ["completed", "failed", "stopped", "killed"]
    /// The last notice of a new process, which arrives twice: queued, then as a user message.
    private var processNotice: String?

    mutating func observe(_ record: [String: Any], date: Date?) {
        if record["type"] as? String == "user" {
            observeStart(record, date: date)
        }
        // The end notice arrives as a user message, or queued while a turn runs.
        let text = Self.text(of: record)
        guard text.contains("<task-notification>"),
              let status = Self.capture(#"<status>(\w+)</status>"#, in: text), Self.ended.contains(status)
        else { return }
        // A resumed Claude Code lists everything its previous process left running in one notice.
        // Nothing started before a new process still runs, listed or not (FillIt, 26.09.).
        if text.contains("<task-id>__orphan_summary__"), text != processNotice {
            processNotice = text
            let start = date ?? .distantFuture
            open = open.filter { $0.value >= start }
            agents = agents.filter { $0.value >= start }
        }
        // A subagent that left work of its own running reports "completed" and resumes later.
        let agentGoesOn = text.contains("background work of its own still running")
        for id in Self.captures(#"<task-id>(\w+)</task-id>"#, in: text) {
            open[id] = nil
            if !agentGoesOn {
                agents[id] = nil
            }
        }
    }

    private mutating func observeStart(_ record: [String: Any], date: Date?) {
        let result = record["toolUseResult"] as? [String: Any]
        if let id = result?["backgroundTaskId"] as? String {
            open[id] = date ?? .distantPast
        }
        if result?["status"] as? String == "async_launched", let id = result?["agentId"] as? String {
            agents[id] = date ?? .distantPast
        }
        // A finished background agent continued with SendMessage runs again until its next notice.
        if let id = result?["resumedAgentId"] as? String {
            agents[id] = date ?? .distantPast
        }
        if let id = Self.capture(#"Monitor started \(task (\w+)"#, in: Self.text(of: record)) {
            open[id] = date ?? .distantPast
        }
    }

    private static func text(of record: [String: Any]) -> String {
        if record["type"] as? String == "queue-operation" {
            return record["content"] as? String ?? ""
        }
        let content = (record["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            return text
        }
        return (content as? [[String: Any]] ?? []).map { block in
            (block["text"] as? String) ?? (block["content"] as? String) ?? ""
        }.joined(separator: "\n")
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        captures(pattern, in: text).first
    }

    private static func captures(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }
}

public extension ClaudeTranscript {
    /// Background shells and monitors still running for a Claude process started at `processStart`.
    func runningBackgroundTasks(since processStart: Date) -> Int {
        backgroundTaskStarts.count { $0 >= processStart }
    }

    /// Subagents launched in the background by a Claude process started at `processStart`.
    func runningSubagents(since processStart: Date) -> Int {
        subagentStarts.count { $0 >= processStart }
    }
}
