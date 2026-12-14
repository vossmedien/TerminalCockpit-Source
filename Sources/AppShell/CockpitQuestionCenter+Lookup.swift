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

    func staysOwed(_ question: CockpitQuestion) -> Bool {
        ClosedQuestionTracker.isOwed(question, sessionRuns: canOwe(question.sessionID), userTurn: nil)
    }

    static let userAnswerHeadStart: TimeInterval = 5 * 60
    static let answeredGrace: TimeInterval = 30 * 60
}
