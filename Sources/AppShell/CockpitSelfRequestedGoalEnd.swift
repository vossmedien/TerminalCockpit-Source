import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A Claude session cannot type `/goal clear` itself. When the user chose "Ziel beenden" or the goal
/// became impossible, sessions asked the user to type it and Claude's goal check kept them answering:
/// 7D9AB3C9, 0C1EF86D and 218DE87D wrote "Bitte beende das Ziel mit `/goal clear`" for hours on
/// 25.10.2026, partly every four seconds. The session's own request is the same as its own
/// `cockpit_session_goal` clear, which it may always send; the Cockpit carries it out once per reply.
@MainActor
enum CockpitSelfRequestedGoalEnd {
    static var handled: Set<String> = []
    static var failedAt: [String: Date] = [:]
    /// One end per session at a time: a looping goal writes a new reply every few seconds.
    static var running: Set<SessionID> = []
    static let retryAfter: TimeInterval = 10 * 60
    static let reason = "von der Session selbst erbeten"
    static let reportReason = "Rückgabe angenommen"

    /// The session's last reply asks for `/goal clear`, with only goal-check feedback after it.
    static func request(in transcript: ClaudeTranscript) -> ClaudeTranscript.Message? {
        guard transcript.hasActiveGoal || transcript.isGoalPaused,
              let index = transcript.messages.lastIndex(where: { $0.role == .assistant }) else { return nil }
        let later = transcript.messages[(index + 1)...]
        guard later.allSatisfy({ $0.role == .user && $0.text.hasPrefix("Stop hook feedback") }) else { return nil }
        let reply = transcript.messages[index]
        // Written under the goal active now: a goal set after the reply is not the one it asks to end.
        // A notice outside the read tail is older than every reply in it.
        if let setAt = transcript.goalSetAt {
            guard let written = reply.date, written > setAt else { return nil }
        }
        return asksForGoalClear(reply.text) ? reply : nil
    }

    static func endsOnHookFeedback(_ transcript: ClaudeTranscript) -> Bool {
        transcript.messages.last { $0.role == .user }?.text.hasPrefix("Stop hook feedback") == true
    }

    /// The worker's report is its last word: a goal check that answered it since (327E3832, 31.10.2026:
    /// report accepted, deploy not in its order, "Goal not yet met" went on) keeps only an idle round going.
    /// Anything else said to it since is new work, and a goal set after the report is a new goal.
    /// Only a read reaching back over the report shows all of that; a tail that starts later proves nothing.
    static func hookHoldsReported(_ transcript: ClaudeTranscript, reportedAt: Date) -> Bool {
        guard transcript.hasActiveGoal, !transcript.isGoalPaused, transcript.goalSetAt.map({ $0 < reportedAt }) ?? true,
              let oldest = transcript.messages.lazy.compactMap(\.date).first, oldest <= reportedAt
        else { return false }
        let since = transcript.messages.filter { $0.role == .user && ($0.date ?? .distantPast) > reportedAt }
        return !since.isEmpty && since.allSatisfy { $0.text.hasPrefix("Stop hook feedback") }
    }

    /// "Bitte beende es mit `/goal clear`", "Please run /goal clear", "wenn du `/goal clear` tippst": one
    /// of a few fixed ask forms holds the command in its own clause, and no negation or proviso stands in
    /// its sentence ("/goal clear ist dafür nicht nötig", "nutze X statt /goal clear"). A description is no
    /// ask: "Fix: endSessionGoal tippt `/goal clear` nach Turn-Ende" ended a goal through "tipp" and the
    /// "run" in "turn". In doubt it is none: a missed ask leaves the goal running, a wrong one ends work.
    static func asksForGoalClear(_ text: String) -> Bool {
        sentences(text).contains { sentence in
            guard matches(sentence, Pattern.command), !matches(sentence, Pattern.negation),
                  !matches(sentence, Pattern.report) else { return false }
            return clauses(sentence).contains { clause in
                matches(clause, Pattern.command) && Pattern.asks.contains { matches(clause, $0) }
            }
        }
    }

    private enum Pattern {
        static let command = #"(?<![\w/])/goal\s+clear\b"#
        static let negation = #"\b(nicht|kein\w*|nie|niemals|ohne|statt|anstatt|nur|außer|falls|not|no|never|"#
            + #"without|instead|only|unless|if|\w+n't)\b"#
        /// A commit subject or fix list item ("1206dd21 fix: …") reports a change.
        static let report = #"^\s*([0-9a-f]{7,40}\s+)?(fix|feat|chore|docs|refactor|perf|release|commit|revert)\b"#
        static let asks = [
            // An imperative opening the clause, with the command as its object: "Tippe /goal clear",
            // "bitte beende es mit /goal clear"; not "führe die Tests zu /goal clear aus".
            #"^\s*((bitte|please|jetzt|nun|dann|einfach|now|then|just)\s+)*((tippe|gib|führe|sende|schicke|"#
                + #"run|type|enter|execute|send)\s+(bitte\s+)?/goal\s+clear|beende\s+(bitte\s+)?"#
                + #"(das ziel|dein ziel|es)\s+(bitte\s+)?mit\s+/goal\s+clear)\b"#,
            // "Bitte /goal clear eingeben", "bitte das Ziel mit /goal clear beenden".
            #"^\s*bitte\s+((das|dein|mein) ziel\s+mit\s+)?/goal\s+clear\s+"#
                + #"(eingeben|eintippen|tippen|ausführen|senden|schicken|beenden)\b"#,
            // Addressed to the reader: "wenn du /goal clear tippst", "you need to run /goal clear".
            #"\bdu\b.*\b(tippst|eingibst|ausführst|sendest|schickst)\b"#,
            #"\byou (need to|have to|must) (run|type|enter)\s+/goal\s+clear\b"#,
        ]
    }

    /// Lowercased sentences without code, quotes and block quotes: they report what someone wrote. A line
    /// break inside a paragraph is layout ("Bitte beende das Ziel mit:\n/goal clear"); a blank line or a
    /// list item starts another sentence, and "nicht erfüllbar." before the command is another one too.
    private static func sentences(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: #"```[\s\S]*?(```|$)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"`\s*(/goal\s+clear)\s*`"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"`[^`]*`"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\s*>.*$"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(^|\n)\s*(\n|[-*•]\s|\d+[.)]\s)"#, with: "$1. ", options: .regularExpression)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"[„“”"«»‚][^„“”"«»‚‘]*[„“”"«»‘]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"(^|\s)'[^']*'"#, with: " ", options: .regularExpression)
            .split(whereSeparator: { ".!?;".contains($0) }).map(String.init)
    }

    /// Clauses split at commas, colons, dashes and brackets; a bare command after a colon belongs to the
    /// clause before it ("Bitte beende das Ziel mit: /goal clear"), a noun before one does not ("Tipp:").
    private static func clauses(_ sentence: String) -> [String] {
        var clauses: [String] = []
        for part in sentence.split(whereSeparator: { ",:()–—".contains($0) }).map(String.init) {
            if let last = clauses.last, part.range(of: #"^\s*/goal\s+clear\s*$"#, options: .regularExpression) != nil {
                clauses[clauses.count - 1] = last + " " + part
            } else {
                clauses.append(part)
            }
        }
        return clauses
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    static func key(conversation: UUID, reply: ClaudeTranscript.Message) -> String {
        conversation.uuidString + "|" + (reply.recordID ?? reply.text)
    }

    /// Once per reply; a failed end may be tried again after `retryAfter`.
    static func claim(_ key: String, now: Date = Date()) -> Bool {
        if let failed = failedAt[key] {
            guard now.timeIntervalSince(failed) >= retryAfter else { return false }
            failedAt[key] = nil
            handled.remove(key)
        }
        return handled.insert(key).inserted
    }
}

extension CockpitRootView {
    /// From the watchdog's pass: ends the goal a session asked to end, as its own request.
    func endSelfRequestedGoal(_ session: WorkspaceSession, conversation: UUID, transcript: ClaudeTranscript) {
        guard let reply = CockpitSelfRequestedGoalEnd.request(in: transcript) else { return }
        CockpitOrchestrationLog.logger.notice("session asked to end its goal in \(session.project, privacy: .public)")
        endOwnGoal(
            session, key: CockpitSelfRequestedGoalEnd.key(conversation: conversation, reply: reply),
            reason: CockpitSelfRequestedGoalEnd.reason, transcript: transcript,
        )
    }

    /// From the watchdog's pass: a reported worker the goal check keeps answering ends as if it had asked.
    func endReportedGoal(_ session: WorkspaceSession, conversation: UUID, transcript: ClaudeTranscript) {
        // The hook's own feedback comes first: the report lookup reads the delegation records.
        guard transcript.hasActiveGoal, CockpitSelfRequestedGoalEnd.endsOnHookFeedback(transcript),
              let reportedAt = workerReportAccepted(session),
              CockpitSelfRequestedGoalEnd.hookHoldsReported(transcript, reportedAt: reportedAt) else { return }
        CockpitOrchestrationLog.logger.notice("reported worker's goal ends in \(session.project, privacy: .public)")
        endOwnGoal(
            session, key: "report|" + conversation.uuidString + "|\(reportedAt.timeIntervalSince1970)",
            reason: CockpitSelfRequestedGoalEnd.reportReason, transcript: transcript,
        )
    }

    /// When the Cockpit took this worker's report: its lead's link, or the receipt of an external delegation.
    private func workerReportAccepted(_ session: WorkspaceSession) -> Date? {
        let link = CockpitWorkerLinks.shared.links[session.id]
        if let link, link.reported {
            return link.reportedAt ?? link.startedAt
        }
        let delegation = link?.delegationID
            ?? CockpitOrchestratorWorkers.all().first { $0.value.tile == session.id.rawValue }?.key
        return delegation.flatMap { DelegationInbox.standard.agentReceipt(id: $0)?.report?.reportedAt }
    }

    private func endOwnGoal(
        _ session: WorkspaceSession, key: String, reason: String, transcript: ClaudeTranscript,
    ) {
        guard !CockpitSelfRequestedGoalEnd.running.contains(session.id), CockpitSelfRequestedGoalEnd.claim(key) else {
            return
        }
        CockpitSelfRequestedGoalEnd.running.insert(session.id)
        Task {
            defer { CockpitSelfRequestedGoalEnd.running.remove(session.id) }
            do {
                let line = try await endSessionGoal(
                    session, reason: reason, expectedObjective: transcript.goalCondition, waitsForTurnEnd: true,
                )
                CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
            } catch {
                CockpitSelfRequestedGoalEnd.failedAt[key] = Date()
                CockpitOrchestrationLog.logger.error(
                    "own goal end failed in \(session.project, privacy: .public): \(error.localizedDescription)",
                )
            }
        }
    }
}
