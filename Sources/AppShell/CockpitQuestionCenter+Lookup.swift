import CoreDomain
import Foundation

extension CockpitQuestionCenter {
    /// What the user sees and can answer: the questions the sessions ask now and those still owed.
    var desk: [CockpitQuestion] {
        all + owed
    }

    func question(id: String) -> CockpitQuestion? {
        desk.first { $0.id == id }
    }

    /// The question a banner's reply or button goes to: its own, or the one of its session that took
    /// the banner over since, in other words or from another read.
    func questionForBanner(_ id: String) -> CockpitQuestion? {
        question(id: id) ?? sessionBanners.successor(of: id).flatMap(question(id:))
    }

    /// Whether a question gone from this read is still owed to the user (`ClosedQuestionTracker.isOwed`):
    /// it was on the desk (one YOLO or the coordinator took never was), it is not answered from
    /// there, and its session asks no newer question of its own, which takes its place here as in the
    /// Inbox (`InboxHygiene.supersedeQuestions`). An approval or a selection on its screen in between
    /// has no occurrence of its own: it is no such question and no answer either. One taken back from the
    /// Inbox after a restart counts its session as running while it may still be starting.
    /// A newer question of the session on the desk takes its place too (TC#129): questions taken back from
    /// the Inbox after a restart are all owed at once, and none gave way to another. One session stood with
    /// three questions (09:40, 10:29, 10:30 UTC, 19.11.2026) in the feed and on the iPhone.
    func owes(
        _ read: [CockpitQuestion], on desk: [CockpitQuestion], now: Date,
    ) -> (CockpitQuestion) -> Bool {
        let asking = Set(read.filter { $0.occurrenceID?.isEmpty == false }.map(\.sessionID))
        let shown = Set(desk.map(\.id)), restoring = closures.restoring(at: now)
        let newest = Self.newestOwable(read + desk)
        return { [self] question in
            shown.contains(question.id) && !wasAnswered(question) && !asking.contains(question.sessionID)
                && newest[question.sessionID]?.id == question.id
                && ClosedQuestionTracker.isOwed(
                    question, sessionRuns: canOwe(question.sessionID) || restoring.contains(question.id),
                    userTurn: userTurn(question.sessionID), now: now,
                )
        }
    }

    /// Each session's newest question of the kind that can be owed (`ClosedQuestionTracker.isOwed`); the
    /// higher ID decides between two asked at the same time, so exactly one stays.
    private static func newestOwable(_ questions: [CockpitQuestion]) -> [SessionID: CockpitQuestion] {
        questions.reduce(into: [:]) { newest, question in
            guard question.route == .terminal, question.source == .turnEnd, question.dialog == nil,
                  let askedAt = question.askedAt else { return }
            if let kept = newest[question.sessionID], let keptAt = kept.askedAt,
               (keptAt, kept.id) >= (askedAt, question.id) {
                return
            }
            newest[question.sessionID] = question
        }
    }

    /// The session went on from this question while the user still owes its answer: a late answer goes
    /// in as the session's next input.
    func isOwed(_ question: CockpitQuestion) -> Bool {
        owed.contains { $0.id == question.id }
    }

    /// The user still owes this session an answer: it stays awake for it and is not "fertig" yet.
    func owesAnswer(to sessionID: SessionID) -> Bool {
        owed.contains { $0.sessionID == sessionID }
    }

    /// A Claude turn that ended on words, with nothing on screen to choose from: typed text starts a
    /// new turn. A Codex session waiting on input may have its own input request open, which typed
    /// words would answer; it keeps holding notes like a dialog.
    static func isTurnEndPrompt(_ question: CockpitQuestion) -> Bool {
        question.route == .terminal && question.source == .turnEnd && question.origin == nil
            && question.choices.isEmpty && question.freeTextChoice == nil
            && question.dialog == nil && question.dialogOccurrenceKey == nil
    }

    /// A turn-end question that stays on the desk as owed once its session went on without the user's
    /// answer (`ClosedQuestionTracker.isOwed`) takes no head start over notes (`blocksNoteInput`): the note
    /// no longer costs the user the question. The head start held notes for up to 5 min (#163: 200 s and
    /// 263 s after a prose turn end); a question that cannot be owed keeps it.
    func staysOwed(_ question: CockpitQuestion) -> Bool {
        ClosedQuestionTracker.isOwed(question, sessionRuns: canOwe(question.sessionID), userTurn: nil)
    }

    static let userAnswerHeadStart: TimeInterval = 5 * 60
    static let answeredGrace: TimeInterval = 30 * 60
}
