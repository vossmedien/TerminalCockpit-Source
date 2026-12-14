import Foundation

/// A goal session that has nothing left to do by itself: Claude's `/goal` check after each turn
/// finds the goal unmet and starts the next turn, which only says again that it waits (for the
/// user, a device, an approval). Every round costs a full model turn.
public struct ClaudeGoalLoop: Equatable, Sendable {
    /// Idle rounds within the window.
    public let rounds: Int
    /// What the session keeps answering, i.e. what it waits for.
    public let lastReply: String
    public let since: Date
    /// When the goal check started its latest round.
    public let lastRound: Date
}

/// One round of the goal check: when it started, how many tools it called and what it last said.
public struct ClaudeGoalRound: Equatable, Sendable {
    public let start: Date
    public let tools: Int
    public let reply: String

    public init(start: Date, tools: Int = 0, reply: String = "") {
        (self.start, self.tools, self.reply) = (start, tools, reply)
    }
}

/// Collects the rounds Claude's goal check started (a "Stop hook feedback" record each) and what
/// each round did. A round without tool calls whose reply is short or repeats another is idle.
struct GoalLoopTracker {
    struct Round {
        let start: Date
        var tools = 0
        /// Reads of background work (a build, a test run): waiting on it is progress, not a standstill.
        var polls = 0
        var reply = ""
    }

    static let window: TimeInterval = 5 * 60
    static let minimumRounds = 6
    static let shortReply = 400
    /// Rounds in a row that end on the same reply, however slow and whatever tools they call: the
    /// goal check keeps finding the goal unmet and Claude keeps saying why it cannot finish
    /// (user request 17.10.2026: stop after a few such rounds instead of burning quota).
    static let repeatedRounds = 4
    static let repeatedSimilarity = 0.8
    /// Rounds in a row that each open on a "⛔" blocker line (ADR 0037), however it is worded and
    /// with at most a tool search each, close together: bb0f14be reworded "⛔ Blocker: … nicht verbunden"
    /// and searched its tools again in each of 307 rounds (18.11.2026), so neither rule above held. A
    /// worker that names a blocker (ADR 0037) while it works on other parts calls more tools. A round that
    /// opens on "Unverändert" says the same without the sign: the reported adpilot worker 34530F7E answered
    /// "Unverändert: Ich warte auf den Lead …" in other words and read the board each round (TC#190).
    static let blockerRounds = 3
    static let blockerTools = 2
    static let blockerWindow: TimeInterval = 30 * 60
    static let pollTools: Set<String> = ["BashOutput", "TaskOutput", "Monitor"]

    private(set) var rounds: [Round] = []
    /// Claude gave up by itself ("goal checks kept finding it unmet") and waits for a message.
    private(set) var capped = false
    /// When a message last reached the session (the user, the Cockpit, a lead, a goal command).
    private(set) var lastInputAt: Date?

    mutating func observe(_ record: [String: Any], date: Date?) {
        switch record["type"] as? String {
        case "user": observeUser(record, date: date)
        case "attachment" where ClaudePeerTranscript.userMessage(of: record) != nil:
            rounds.removeAll()
            capped = false
            lastInputAt = date ?? lastInputAt
        case "attachment" where Self.isRelayedNote(record):
            // A lead's note or the orchestrator's message reaches the session as new work.
            lastInputAt = date ?? lastInputAt
        case "assistant":
            guard !rounds.isEmpty else { return }
            let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            let uses = blocks.filter { $0["type"] as? String == "tool_use" }
            rounds[rounds.count - 1].tools += uses.count
            rounds[rounds.count - 1].polls += uses.count { Self.pollTools.contains($0["name"] as? String ?? "") }
            let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // "No response requested." answers a background event, not the goal: it says nothing
            // about what the session waits for.
            if !text.isEmpty, text != "No response requested." {
                rounds[rounds.count - 1].reply = text
            }
        case "system":
            if (record["content"] as? String)?.contains("goal checks kept finding it unmet") == true {
                capped = true
            }
        default: break
        }
    }

    private mutating func observeUser(_ record: [String: Any], date: Date?) {
        let content = (record["message"] as? [String: Any])?["content"]
        let text = content as? String
            ?? (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        if record["isMeta"] as? Bool == true, text.hasPrefix("Stop hook feedback"), let date {
            rounds.append(.init(start: date))
            if rounds.count > 64 {
                rounds.removeFirst(rounds.count - 64)
            }
        } else if ClaudePeerTranscript.userMessage(of: record) != nil
            || (record["isMeta"] as? Bool != true && !text.isEmpty
                && (!text.hasPrefix("<") || text.contains("Goal set:") || text.contains("Goal cleared"))) {
            // The user (or the Cockpit) wrote: whatever came before is answered.
            rounds.removeAll()
            capped = false
            lastInputAt = date ?? lastInputAt
        }
    }

    /// A message relayed over the session's own channel (`cockpit_note`, the orchestrator), not the Cockpit's
    /// automatic notices ("Terminal Cockpit · Cockpit", e.g. parallel work on the same files).
    static func isRelayedNote(_ record: [String: Any]) -> Bool {
        let attachment = record["attachment"] as? [String: Any]
        guard attachment?["type"] as? String == "queued_command",
              let origin = attachment?["origin"] as? [String: Any] ?? record["origin"] as? [String: Any],
              origin["kind"] as? String == "peer" else { return false }
        return origin["name"] as? String != "Terminal Cockpit · Cockpit"
    }

    var publicRounds: [ClaudeGoalRound] {
        rounds.map { ClaudeGoalRound(start: $0.start, tools: $0.tools, reply: $0.reply) }
    }

    /// At least six rounds in five minutes, three in four of them idle, the latest among them; the
    /// latest rounds all ending on the same reply; or the latest rounds each naming a blocker.
    var loop: ClaudeGoalLoop? {
        guard let last = rounds.last?.start else { return nil }
        return idleLoop(last: last) ?? repeatedLoop(last: last) ?? blockerLoop(last: last)
    }

    /// The rounds with a reply so far: the latest one may still be open. In a fast Stop-hook loop the next
    /// round starts as soon as the reply is written, so the latest round has none yet whenever the transcript
    /// is read and would break every count of replies (TC#52). Its start still tells the loop's freshness.
    private var closedRounds: ArraySlice<Round> {
        rounds.last?.reply.isEmpty == true ? rounds.dropLast() : rounds[...]
    }

    private func blockerLoop(last: Date) -> ClaudeGoalLoop? {
        let answered = closedRounds.suffix(Self.blockerRounds)
        guard answered.count == Self.blockerRounds, let latest = answered.last, let first = answered.first,
              latest.start.timeIntervalSince(first.start) <= Self.blockerWindow,
              answered.allSatisfy({ Self.standsStill($0) })
        else { return nil }
        return .init(rounds: answered.count, lastReply: latest.reply, since: first.start, lastRound: last)
    }

    /// A round with at most a tool search or board read that opens on a blocker, or says nothing changed
    /// while it reads no background work: "Unverändert – Build läuft noch" with a `BashOutput` is waiting
    /// on its own progress.
    private static func standsStill(_ round: Round) -> Bool {
        guard round.tools <= blockerTools, opensWithStandstill(round.reply) else { return false }
        return opensWithBlocker(round.reply) || round.polls == 0
    }

    static func opensWithBlocker(_ reply: String) -> Bool {
        reply.split(whereSeparator: \.isNewline).first?.contains("⛔") == true
    }

    /// The reply's first line names a blocker ("⛔") or is "Unverändert" / "Unchanged" as a statement of its
    /// own ("Unverändert: …", "**Unverändert.**", "Unchanged – …"), emphasis aside. "Unverändert bleibt nur
    /// der Lint" reports progress, and a later line ("Schritt 2/4 …\nUnverändert: Lint.") does not count.
    static func opensWithStandstill(_ reply: String) -> Bool {
        if opensWithBlocker(reply) {
            return true
        }
        guard let opening = reply.split(whereSeparator: \.isNewline).first else { return false }
        let start = opening.drop { !$0.isLetter }
        let word = start.prefix { $0.isLetter }
        guard ["unverändert", "unchanged"].contains(word.lowercased()) else { return false }
        let next = start.dropFirst(word.count).drop { $0 == "*" || $0 == "_" || $0 == " " }.first
        return next.map { ".:!,–—-".contains($0) } ?? true
    }

    private func idleLoop(last: Date) -> ClaudeGoalLoop? {
        let recent = rounds.filter { last.timeIntervalSince($0.start) <= Self.window }
        let answered = recent.filter { $0.tools > 0 || !$0.reply.isEmpty }
        let idle = answered.filter { round in
            round.tools == 0 && (round.reply.count <= Self.shortReply
                || answered.contains { $0.start != round.start && Self.similar($0.reply, round.reply) })
        }
        guard idle.count >= Self.minimumRounds, idle.count * 4 >= answered.count * 3,
              let latest = answered.last, idle.last?.start == latest.start, let first = idle.first
        else { return nil }
        return .init(rounds: idle.count, lastReply: latest.reply, since: first.start, lastRound: last)
    }

    private func repeatedLoop(last: Date) -> ClaudeGoalLoop? {
        // Consecutive rounds, nearly the same words: "Schritt 3/10 erledigt" → "Schritt 4/10 …" is progress.
        let answered = closedRounds.suffix(Self.repeatedRounds)
        guard answered.count == Self.repeatedRounds, let latest = answered.last, let first = answered.first,
              answered.allSatisfy({ Self.repeats($0.reply, latest.reply) })
        else { return nil }
        return .init(rounds: answered.count, lastReply: latest.reply, since: first.start, lastRound: last)
    }

    /// The same reply again: nearly the same words overall and in its opening line, so a progress
    /// template ("Schritt 3/10 erfolgreich abgeschlossen" + the same summary) stays work; or the same
    /// blocker named in other words.
    static func repeats(_ reply: String, _ latest: String) -> Bool {
        let opening = { (text: String) in text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "" }
        return similar(reply, latest, threshold: repeatedSimilarity)
            && similar(opening(reply), opening(latest), threshold: repeatedSimilarity)
            || sameBlocker(reply, latest)
    }

    /// Both replies open with a "⛔" blocker line (ADR 0037) naming mostly the same cause, however the
    /// rest is worded: a vsmBooking worker repeated "Blocker: Das Branding … Owner-Login mit MFA fehlt"
    /// for 15 rounds, each time phrased a little differently (17.10.2026).
    static func sameBlocker(_ first: String, _ second: String) -> Bool {
        let opening = { (text: String) in
            text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        }
        let (one, two) = (opening(first), opening(second))
        return one.contains("⛔") && two.contains("⛔") && similar(one, two)
    }

    /// Mostly the same words, ignoring case, punctuation and emphasis.
    static func similar(_ first: String, _ second: String, threshold: Double = 0.6) -> Bool {
        let words: (String) -> Set<String> = { text in
            Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        }
        let (one, two) = (words(first), words(second))
        guard !one.isEmpty, !two.isEmpty else { return false }
        return Double(one.intersection(two).count) / Double(one.union(two).count) >= threshold
    }
}
