import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// A supervised session's question goes to the coordinator and, a few seconds later, to the user; one
/// answer goes in, never both. The coordinator's message is not delivered while the user or YOLO answers
/// (`coordinatorHold`, wired in `installAnswerRace`); the user's answer is not typed once a message of
/// the coordinator's reached the session after the question was asked, and waits while one is on its way.
/// For a question the user still owes after its session went on, only the coordinator's answer counts.
enum CockpitAnswerRace {
    /// Only a question answered by typing into the session races the coordinator: its dialogs and
    /// approvals take no typed text from it, and its own or a delegation's questions are the user's.
    static func applies(to route: CockpitQuestion.Route) -> Bool {
        route == .terminal
    }

    /// The user's answer still goes in: no message of the coordinator's reached the session after the
    /// question was asked.
    static func userAnswerGoes(askedAt: Date?, coordinatorReached: Date?) -> Bool {
        guard let coordinatorReached, let askedAt else { return true }
        return coordinatorReached < askedAt
    }

    static let answeredByCoordinatorText = String(
        localized: "Der Koordinator hat diese Frage gerade beantwortet; deine Antwort wurde nicht zusätzlich getippt.",
        bundle: .main,
    )
    static let coordinatorTextWaitingText = String(
        localized: """
        Im Eingabefeld der Session steht noch eine unbestätigte Nachricht des Koordinators; deine Antwort \
        wurde nicht dazugetippt. Bitte in der Session nachsehen.
        """,
        bundle: .main,
    )

    /// This delivery was not typed because the coordinator's answer came first: no failure of the user's.
    @MainActor
    static func coordinatorAnsweredFirst(_ actionID: UUID) -> Bool {
        CockpitQuestionDelivery.peek(actionID)?.text == answeredByCoordinatorText
    }
}

extension CockpitRootView {
    /// Once, when the question loop starts.
    func installAnswerRace() {
        orchestration?.deliveryHold = { questionCenter.coordinatorHold(for: $0) }
    }

    /// Waits while a message of the coordinator's is on its way to the question's session (at most as
    /// long as an answer waits for a free input line); false when one reached the session after the
    /// question was asked, so the user's answer is not typed on top of it, and while one still stands
    /// unsent in the session's input box, which typing the answer would send first.
    func coordinatorLeavesAnswer(_ question: CockpitQuestion, actionID: UUID?) async -> Bool {
        guard CockpitAnswerRace.applies(to: question.route), let orchestration else { return true }
        let until = Date().addingTimeInterval(CockpitSessionInputs.answerDeadline)
        while orchestration.isDelivering(to: question.sessionID), Date() < until {
            try? await Task.sleep(for: .milliseconds(500))
        }
        if coordinatorTextWaits(in: question.sessionID) {
            CockpitOrchestrationLog.logger.notice(
                "answer for \(question.project, privacy: .public) not typed: the coordinator's text waits in the box",
            )
            CockpitQuestionDelivery.note(actionID, CockpitAnswerRace.coordinatorTextWaitingText)
            return false
        }
        // An owed question's session went on already: a coordinator message that reached it since is
        // no answer, only the coordinator's own answer to the question is.
        let reached = questionCenter.isOwed(question)
            ? orchestration.coordinatorAnswered[question.sessionID]
            : orchestration.coordinatorReached[question.sessionID]
        // A failed delegation's card is the Cockpit's notice; no coordinator message answers it.
        guard question.origin == .delegation || CockpitAnswerRace.userAnswerGoes(
            askedAt: questionAskedAt(question), coordinatorReached: reached,
        ) else {
            CockpitOrchestrationLog.logger.notice(
                "answer for \(question.project, privacy: .public) not typed: the coordinator answered first",
            )
            CockpitQuestionDelivery.note(actionID, CockpitAnswerRace.answeredByCoordinatorText, .handled)
            return false
        }
        return true
    }

    /// When this instance of the question began (`CockpitQuestionInstance`), carried by the question
    /// itself; the words' first sight only for a question that has no instance. That sight is kept for
    /// ten minutes after the words are gone and belonged to an earlier instance of the same words.
    func questionAskedAt(_ question: CockpitQuestion) -> Date? {
        question.askedAt ?? CockpitCompanion.shared.firstSeen(question.id)
    }

    /// A message of the coordinator's pasted into the Claude tile whose Return never went through: the
    /// next typed answer would submit it first, and both would go in.
    private func coordinatorTextWaits(in sessionID: SessionID) -> Bool {
        guard let pending = ClaudeUnsentMessages.pending[sessionID],
              pending.hasPrefix(ClaudeCockpitRelay.orchestratorHeader),
              let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle
        else { return false }
        return ClaudeInputBox.contains(pending, in: lifecycle.liveInputScreenText)
    }

    /// The user's answer from the card or a banner was not typed because the coordinator's came first,
    /// or waits in the input box: the session's notice says so instead of "kam nicht an". The iPhone
    /// reads the same from its command's note.
    @discardableResult
    func noticeCoordinatorAnswered(_ question: CockpitQuestion, actionID: UUID) -> Bool {
        guard let note = CockpitQuestionDelivery.peek(actionID),
              [CockpitAnswerRace.answeredByCoordinatorText, CockpitAnswerRace.coordinatorTextWaitingText]
              .contains(note.text)
        else { return false }
        noticeCoordinatorAnswer(question, text: note.text)
        return true
    }

    /// A closed banner may explain the race, but never regain permission to type an answer.
    func noticeCoordinatorAnswer(_ question: CockpitQuestion, text: String) {
        CockpitSessionNotices.post(
            .init(
                kind: .replyFailed, title: String(localized: "Antwort nicht getippt", bundle: .main),
                body: question.project + ": " + text,
            ),
            sessionID: question.sessionID,
        )
    }
}
