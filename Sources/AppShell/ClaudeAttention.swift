import ClaudeCLIAdapter
import CompanionAPI
import CoreDomain
import Foundation

/// What a Claude session needs from the user, read from its transcript: Claude has no thread
/// status like Codex's "waitingOnUserInput", so without this its questions reached nobody.
struct ClaudeAttention: Equatable {
    /// A question dialog open in the terminal; only the terminal can answer it.
    var dialog: String?
    /// Its steps as Claude wrote them; the screen says which one is open.
    var dialogOutline: ClaudeDialogOutline?
    /// Native tool-use ID of the open dialog, stable over process restarts.
    var dialogOccurrenceID: String?
    /// What the session wrote in the turn that opened the dialog: its own context for YOLO's guard.
    var dialogTurnText: String?
    /// The turn ended on "❓ Entscheidung:" and nothing carries the session on: the one question card.
    var question: String?
    /// The turn ended on a request in its prose: no card, no count, but no finished session either.
    var proseRequest: String?
    /// Native transcript record ID of the turn-end question.
    var questionOccurrenceID: String?
    /// The finished turn's last message, for Jev to judge; not part of what the user sees.
    var turnEnd: String?
    /// Native record ID of that message: the occurrence of a question Jev finds in it (TC#138).
    var turnEndOccurrenceID: String?
    /// Jev's confident reading of what the turn's question needs; shapes its derived answers (TC#147).
    var questionKind: DecisionCatalog.QuestionKind?
    /// The finished turn's reply as the reply convention reads it (`ReplyMarker`), the heuristic's
    /// guess included; `CockpitReplyFlags` decides who hears of it.
    var flag: ReplyMarker.Found?
    /// The reply's native record ID and time: one notice per turn.
    var flagOccurrenceID: String?
    var flagDate: Date?
    struct Flag: Equatable {
        let found: ReplyMarker.Found
        let occurrenceID: String?
        let date: Date?
    }

    /// Completed records remain eligible when a following turn, question or dialog is already open.
    var flags: [Flag] = []
    /// The "❓ Entscheidung:" the last turn ended on that a goal's Stop hook carried on at once: no question
    /// for "Wartet auf dich", but one the user still owes an answer (`ClosedQuestionTracker.isOwed`, #163).
    var continuedQuestion: ContinuedQuestion?

    struct ContinuedQuestion: Equatable {
        let text: String
        let occurrenceID: String
        let date: Date
    }

    /// The goal Claude found met.
    var achievedGoal: String?
    /// Background shells and monitors of the current Claude process that still run.
    var background = 0
    /// Subagents and workflow runs of the current Claude process that run in the background.
    var subagents = 0
    /// The background work is not known yet: its transcript was not read to the end once.
    var workUnknown = false

    init(_ transcript: ClaudeTranscript, work: SessionBackgroundWork?) {
        self.init(transcript: transcript)
        apply(work)
    }

    /// Everything read from the transcript alone; `ClaudeAttentionCache` keeps it per revision.
    init(transcript: ClaudeTranscript) {
        dialog = transcript.pendingQuestion
        dialogOutline = transcript.pendingDialog
        dialogOccurrenceID = transcript.pendingQuestionToolUseID
        if transcript.pendingQuestion != nil {
            dialogTurnText = Self.turnText(in: transcript.messages)
        }
        // `closingQuestionRecordID` judges the closing question again; one judgement serves both.
        let closing = transcript.pendingQuestion == nil ? transcript.closingQuestion : nil
        question = closing
        proseRequest = transcript.pendingQuestion == nil ? transcript.closingRequest : nil
        let closingRecord = transcript.messages.last { $0.role == .assistant && $0.endsTurn }?.recordID
        questionOccurrenceID = closing == nil ? nil : closingRecord
        turnEnd = transcript.pendingQuestion == nil ? transcript.finishedTurnText : nil
        turnEndOccurrenceID = turnEnd == nil ? nil : closingRecord
        // A goal's continuation ("Stop hook feedback:") is no turn of the user: it pushed the reply before
        // out of view, so each loop turn on the same deviation counted as freshly marked (build 1978).
        let lastOwnTurn = transcript.messages.last {
            $0.role == .user && !$0.text.hasPrefix("[Cockpit") && !$0.text.hasPrefix("Stop hook feedback")
        }?.date
        flags = transcript.finishedReplies.compactMap { reply in
            if let lastOwnTurn, let repliedAt = reply.date, lastOwnTurn > repliedAt {
                return nil
            }
            guard let found = ReplyMarker.find(in: reply.text) ?? ReplyMarker.inferredDeviation(in: reply.text)
            else { return nil }
            return Flag(found: found, occurrenceID: reply.recordID, date: reply.date)
        }
        if transcript.pendingQuestion == nil, let reply = transcript.finishedReply {
            flag = ReplyMarker.find(in: reply.text) ?? ReplyMarker.inferredDeviation(in: reply.text)
            flagOccurrenceID = flag == nil ? nil : reply.recordID
            flagDate = flag == nil ? nil : reply.date
        }
        achievedGoal = transcript.achievedGoal
        // Without an active goal no goal hook carries the turn on; a truncated tail without a notice
        // may still belong to a goal set earlier (`ClaudeActivityMonitor.goalState`).
        let goalMayRun = transcript.hasActiveGoal || (!transcript.hasGoalNotice && transcript.isTailTruncated)
        if transcript.pendingQuestion == nil, closing == nil, goalMayRun {
            continuedQuestion = Self.continuedQuestion(
                in: transcript.messages, hookRounds: transcript.goalRounds.map(\.start),
            )
        }
    }

    /// The assistant's words since the user's last own turn: the turn that asks, without notes or
    /// anything else another session wrote. A goal's "Stop hook feedback" and a typed Cockpit note are no
    /// turn of the user: what the session said before them still frames the dialog it opens after them.
    private static func turnText(in messages: [ClaudeTranscript.Message]) -> String? {
        let start = messages.lastIndex {
            $0.role == .user && !$0.text.hasPrefix("[Cockpit") && !$0.text.hasPrefix("Stop hook feedback")
        }.map { $0 + 1 } ?? 0
        let text = messages[start...].filter { $0.role == .assistant }.map(\.text).joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.suffix(4000))
    }

    /// The session's latest turn end on the decision marker since the user's last own turn, after which
    /// the goal's Stop hook started a round: the goal went on 2 s later, before any read saw the turn rest
    /// (#163, E2E 2012). The hook's "Stop hook feedback" record is `isMeta`, so it is no message; its round
    /// starts (`ClaudeTranscript.goalRounds`, kept since the last message to the session) say the hook went
    /// on. Later rounds that ended without a question keep it: a read only every few seconds may miss the
    /// moment the decision was the last turn end (build 2014: 2–6 s).
    private static func continuedQuestion(
        in messages: [ClaudeTranscript.Message], hookRounds: [Date],
    ) -> ContinuedQuestion? {
        let start = messages.lastIndex {
            $0.role == .user && !$0.text.hasPrefix("[Cockpit") && !$0.text.hasPrefix("Stop hook feedback")
        }.map { $0 + 1 } ?? 0
        guard let index = messages[start...].lastIndex(where: { message in
            guard message.role == .assistant, message.endsTurn, let found = ReplyMarker.find(in: message.text)
            else { return false }
            return found.marker == .decision && !found.isInferred
        }),
            let occurrence = messages[index].recordID, let date = messages[index].date,
            hookRounds.contains(where: { $0 >= date })
        else { return nil }
        return ContinuedQuestion(
            text: messages[index].text.trimmingCharacters(in: .whitespacesAndNewlines), occurrenceID: occurrence,
            date: date,
        )
    }

    /// The session's background work as of this pass; it changes without the transcript.
    mutating func apply(_ work: SessionBackgroundWork?) {
        background = work?.runningBackground ?? 0
        subagents = work?.runningSubagents ?? 0
        workUnknown = work == nil
    }

    var isEmpty: Bool {
        dialog == nil && question == nil && proseRequest == nil && continuedQuestion == nil
            && flags.isEmpty && achievedGoal == nil && background == 0 && subagents == 0
            && !workUnknown
    }
}

extension ClaudeActivityMonitor {
    /// The session's turn ended on a request in its prose (`ClaudeAttention.proseRequest`): it makes no
    /// question card and does not count as waiting (TC#142, ADR 0067), but every gate that would type
    /// into the session, resume its goal or close it holds as for an open question.
    func asksInProse(_ sessionID: SessionID) -> Bool {
        attention[sessionID]?.proseRequest != nil
    }
}

/// One notification per achieved goal. Goals already met when the Cockpit starts were
/// announced before (or long ago) and stay quiet.
@MainActor
enum CockpitGoalAchievements {
    static let key = "cockpit.claude.announced-goals"
    static var isSeeded = false {
        didSet { known = nil }
    }

    /// The markers the last call found recorded, per defaults: a tick whose achieved goals are all known
    /// returns without decoding the stored list (build 1909: 18 main-thread samples, TC#81 E5f).
    private static var known: (defaults: ObjectIdentifier, markers: Set<String>)?

    static func announce(
        _ attention: [SessionID: ClaudeAttention],
        project: (SessionID) -> String?,
        defaults: UserDefaults = .cockpit,
    ) {
        let achieved = attention.compactMap { id, value in
            value.achievedGoal.map { (id, goal: $0, marker: id.rawValue.uuidString + "|" + String($0.prefix(200))) }
        }
        let identity = ObjectIdentifier(defaults)
        if isSeeded, let known, known.defaults == identity, achieved.allSatisfy({ known.markers.contains($0.marker) }) {
            return
        }
        let stored = defaults.stringArray(forKey: key) ?? []
        var announced = Set(stored)
        var added: [String] = []
        for (sessionID, goal, marker) in achieved where announced.insert(marker).inserted {
            added.append(marker)
            guard isSeeded, let project = project(sessionID) else { continue }
            post(project: project, goal: goal, sessionID: sessionID)
        }
        if !isSeeded {
            isSeeded = true
        }
        let kept = Array((stored + added).suffix(200))
        known = (identity, Set(kept))
        // Unchanged maintenance writes still invalidate SwiftUI's AppStorage readers.
        guard !added.isEmpty || stored.count > 200 else { return }
        defaults.set(kept, forKey: key)
    }

    /// With the session's finished task list, if that came moments before, as one banner.
    private static func post(project: String, goal: String, sessionID: SessionID) {
        CockpitSessionNotices.post(.init(
            kind: .goalReached, title: String(localized: "\(project): Ziel erreicht", bundle: .main),
            body: String(NotificationPlainText.from(goal).prefix(300)),
        ), sessionID: sessionID)
    }
}

extension CockpitRootView {
    /// The end of a long turn, from a paragraph start, else a word start, never mid-word.
    nonisolated static func questionExcerpt(_ text: String, limit: Int = 600) -> String {
        guard text.count > limit else { return text }
        // The decision itself must stay in view: bmos 9130c520 (26.10.2026) asked for a DNS entry in its
        // "❓ Entscheidung:" line, and the tail kept only the status after it.
        if let decision = ReplyMarker.find(in: text), decision.marker == .decision, !decision.isInferred {
            let line = "❓ Entscheidung: " + decision.text
            let rest = tailExcerpt(text, limit: max(0, limit - line.count))
            return rest.contains(decision.text) ? rest : line + "\n\n" + rest
        }
        return tailExcerpt(text, limit: limit)
    }

    private nonisolated static func tailExcerpt(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let tail = text.suffix(limit)
        if let paragraph = tail.range(of: "\n\n") {
            return String(tail[paragraph.upperBound...])
        }
        if let space = tail.firstIndex(where: \.isWhitespace) {
            return "… " + tail[tail.index(after: space)...]
        }
        return "… " + tail
    }
}

extension CockpitRootView {
    /// A Claude session's question for the user: a dialog at once (only the terminal answers it), a
    /// question at the end of a turn of a supervised session after the settle; the coordinator has it
    /// from the first read on (`supervisedQuestionShows`).
    func claudeQuestion(for session: WorkspaceSession, supervised: Bool, now: Date) -> CockpitQuestion? {
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              let attention = ClaudeActivityMonitor.shared.attention[session.id]
        else {
            CockpitQuestionLoop.waitingSince[session.id] = nil
            return nil
        }
        if let dialog = attention.dialog {
            let headline = String(localized: "Fragt dich im Terminal:", bundle: .main)
            var question = CockpitQuestion(
                sessionID: session.id, project: session.project, question: headline + "\n\n" + dialog,
                route: .openOnly,
            )
            question.dialog = attention.dialogOutline.map(QuestionDialog.init)
            question.occurrenceID = attention.dialogOccurrenceID
            question.askingTurnText = attention.dialogTurnText
            return question
        }
        guard let question = attention.question else {
            CockpitQuestionLoop.waitingSince[session.id] = nil
            return nil
        }
        let since = CockpitQuestionInstance.since(
            session.id, asking: question, now: now, reachedAfter: messageReached(session),
        )
        guard !supervised || supervisedQuestionShows(session, question: question, since: since, now: now)
        else { return nil }
        let headline = String(localized: "Wartet auf deine Antwort.", bundle: .main)
        var result = CockpitQuestion(
            sessionID: session.id, project: session.project,
            question: headline + "\n\n" + Self.questionExcerpt(question), route: .terminal,
        )
        // The preview may cut a lead's numbered options out of its own message; the card, its list of
        // answers and the iPhone read the whole turn.
        result.fullText = question
        result.askedAt = since
        result.occurrenceID = attention.questionOccurrenceID
        result.questionKind = attention.questionKind
        return result
    }
}
