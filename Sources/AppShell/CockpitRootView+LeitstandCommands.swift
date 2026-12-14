import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import LeitstandFeature
import OrchestrationFeature

/// The command source "Web" (ADR 0064 point 5): a fixed set of actions, each through the function the Mac's own
/// button calls or called (ticket start and task gate: `+LeitstandTasks`). The relay is not trusted: every argument is
/// checked against what the app shows right now,
/// and the session's ledger admits each command id once.
extension CockpitRootView {
    static let leitstandGone = LeitstandCommandResult.rejected(
        "target_gone",
        String(localized: "Schon erledigt oder nicht mehr aktuell. Nichts wurde gesendet.", bundle: .main),
    )
    static let leitstandMalformed = LeitstandCommandResult.rejected(
        "malformed", String(localized: "So lässt sich das nicht beantworten.", bundle: .main),
    )
    private static let leitstandPageChanged = LeitstandCommandResult.rejected(
        "target_gone", String(
            localized: "Der Dialog zeigt inzwischen etwas anderes. Sieh dir die aktuelle Frage an.", bundle: .main,
        ),
    )
    private static let leitstandUndelivered = LeitstandCommandResult.failed(
        "failed", String(localized: "Die Antwort kam nicht an. Sieh am Mac nach.", bundle: .main),
    )

    func executeLeitstand(_ command: LeitstandCommand) async -> LeitstandCommandResult {
        if let refusal = leitstandRefusal(command.action) {
            return refusal
        }
        let actionID = UUID(uuidString: command.id) ?? UUID()
        switch command.action {
        case let .boardVerdict(repository, number, verdict, occurrence, text):
            let issue = BoardIssueReference(repository: repository, number: number)
            return await leitstandVerdict(verdict, note: text, for: issue, seen: occurrence, actionID: actionID)
        case let .boardCapture(text, repository):
            return await leitstandCapture(text: text, repository: repository)
        case let .boardStart(repository, number):
            return await leitstandStart(BoardIssueReference(repository: repository, number: number))
        case let .task(task):
            return await leitstandTask(task)
        case let .questionAnswer(id, session, _, page, event), let .questionChoose(id, session, _, page, event):
            guard let question = leitstandQuestion(id, session: session, page: page, event: event)
            else { return Self.leitstandGone }
            return await leitstandReply(command.action, to: question, actionID: actionID)
        case let .questionApprove(id, session, event), let .questionDecline(id, session, event):
            guard let question = leitstandQuestion(id, session: session, page: nil, event: event)
            else { return Self.leitstandGone }
            return await leitstandReply(command.action, to: question, actionID: actionID)
        }
    }

    private func leitstandReply(
        _ action: LeitstandCommandAction, to question: CockpitQuestion, actionID: UUID,
    ) async -> LeitstandCommandResult {
        switch action {
        case let .questionAnswer(_, _, text, page, _):
            await leitstandAnswer(question, text: text, page: page, actionID: actionID)
        case .questionApprove:
            await leitstandAnswer(question, text: "ja", decision: true, actionID: actionID)
        case .questionDecline:
            await leitstandAnswer(question, text: "nein", decision: true, actionID: actionID)
        case let .questionChoose(_, _, number, page, _):
            await leitstandChoose(question, number: number, page: page, actionID: actionID)
        case .boardVerdict, .boardCapture, .boardStart, .task:
            Self.leitstandMalformed
        }
    }

    /// The gate before every command: the switch, a closing app and the global stop, under which only a
    /// captured ticket passes (it writes one issue and starts no work), as for the iPhone.
    private func leitstandRefusal(_ action: LeitstandCommandAction) -> LeitstandCommandResult? {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else {
            return .rejected("not_permitted", String(localized: "Die App wird gerade beendet.", bundle: .main))
        }
        guard LeitstandSetting.mayAct else { return .rejected("not_permitted", Self.leitstandReadOnly) }
        if case .boardCapture = action {
            return nil
        }
        guard leitstandMayWork() else {
            return .rejected("not_permitted", String(
                localized: "Alle Aktionen sind gestoppt. Gib Starts zuerst ausdrücklich am Mac frei.", bundle: .main,
            ))
        }
        return nil
    }

    private func leitstandMayWork() -> Bool {
        let stop = CockpitGlobalStopPolicy.shared
        return !stop.isStopped && stop.workPermit() != nil
    }

    /// Checked again right before the effect: a stop, the switch or a closing app during a waiting delivery.
    private func leitstandStillCurrent(_ question: CockpitQuestion) -> @MainActor () -> Bool {
        let permit = CockpitGlobalStopPolicy.shared.workPermit()
        return {
            isPrimaryWindow && !CockpitRunningSessionMemory.isTerminating && LeitstandSetting.mayAct
                && permit.map { CockpitGlobalStopPolicy.shared.isCurrent($0) } == true
                && !CockpitScopeStopLatch.shared.blocks(session: question.sessionID)
        }
    }

    /// The open question a command names. A dialog that keeps its id across pages (a Claude dialog's
    /// tool use) is only the same target on the page the browser showed, as for the iPhone. An `eventID` (TC#179)
    /// finds the question before its id does; one no open question's waiting entry carries finds none.
    func leitstandQuestion(
        _ id: String, session: String?, page: String?, event: String?, listed: [InboxDecisionEntry]? = nil,
    ) -> CockpitQuestion? {
        let found = if let event {
            questionCenter.desk.first { leitstandNames($0, event: event, listed: listed) }
        } else {
            questionCenter.question(id: id)
        }
        guard let question = found,
              session.map({ $0 == Self.leitstandID(question.sessionID) }) ?? true else { return nil }
        if question.apiQuestionPageKey != nil || page?.hasPrefix("api:") == true {
            guard page == question.apiQuestionPageKey else { return nil }
        }
        return question
    }

    /// TC#179: whether `event` is the entry the question row carries and waits in the list `decisions.json` was
    /// last written with; an outdated or another decision names no question, never a guessed one.
    func leitstandNames(_ question: CockpitQuestion, event: String?, listed: [InboxDecisionEntry]? = nil) -> Bool {
        guard let event else { return true }
        let entries = listed ?? CockpitInboxHygieneClock.lastPublished ?? []
        let waiting = Set(entries.filter { $0.status == "waiting" }.map(\.eventID))
        let tile = CockpitInboxTileDialog.eventPrefix + CockpitInboxTileDialog.Kind.question.rawValue + "|"
        let own = Self.leitstandEventID(
            inbox: inboxQuestionOccurrence(question).map(CockpitInboxProjection.questionEventID),
            tile: tile + question.id, listed: waiting,
        )
        return own == event
    }

    /// Typed words, or yes and no for a delegation. Words reach a dialog only through its free-text row,
    /// and only on the page they were written for: on another they would land in that page's text row.
    private func leitstandAnswer(
        _ question: CockpitQuestion, text: String, page: String? = nil, decision: Bool = false, actionID: UUID,
    ) async -> LeitstandCommandResult {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words.count <= 8000, leitstandAccepts(question, decision: decision) else {
            return Self.leitstandMalformed
        }
        if question.route == .openOnly, !question.choices.isEmpty {
            guard let page, TerminalChoicePage.samePage(
                page, currentPrompt: question.choicePrompt, options: question.choices, dialog: question.dialog,
            ) else { return Self.leitstandPageChanged }
        }
        let delivered = await deliverQuestionConfirmed(
            question, text: words, recordAsUser: true, actionID: actionID,
            stillCurrent: leitstandStillCurrent(question),
        )
        return delivered ? .done : Self.leitstandUndelivered
    }

    /// Protected ground is answered at the Mac; the row says so (`macOnly`).
    private func leitstandNeedsMac(_ question: CockpitQuestion) -> Bool {
        let text = question.completeText
        return OrchestrationProtectedGround.concerns(text) || OrchestrationYoloPolicy.isSensitive(text)
    }

    private func leitstandAccepts(_ question: CockpitQuestion, decision: Bool) -> Bool {
        guard !leitstandNeedsMac(question) else { return false }
        switch question.route {
        case .delegation: return true
        case .openOnly: return !decision && (question.freeTextChoice != nil || question.choices.isEmpty)
        default: return !decision
        }
    }

    /// An option of a terminal dialog, pressed like a click on the Mac's card — or delivered through the
    /// bound project lead's input journal (`CockpitLeadAnswerJournal`) without terminal keystrokes (TC#331).
    private func leitstandChoose(
        _ question: CockpitQuestion, number: Int, page: String?, actionID: UUID,
    ) async -> LeitstandCommandResult {
        guard let choice = question.choices.first(where: { $0.number == number }), !leitstandNeedsMac(question)
        else { return Self.leitstandMalformed }
        if routesChoiceToLeadJournal(question, choice) {
            let delivered = await deliverQuestionConfirmed(
                question, text: Self.leadChoiceText(choice), recordAsUser: true, actionID: actionID,
                stillCurrent: leitstandStillCurrent(question),
            )
            return delivered ? .done : Self.leitstandUndelivered
        }
        guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning else {
            return .rejected("target_gone", String(localized: "Die Session läuft nicht mehr.", bundle: .main))
        }
        let screen = runtime.lifecycle.liveScreenText
        let onPage = page.map { TerminalChoicePage.samePage($0, screen: screen, dialog: question.dialog) } ?? true
        guard onPage, TerminalChoiceParser.stillOffers(
            choice, from: question.choices, screen: screen, prompt: question.choicePrompt,
        ), leitstandStillCurrent(question)(), chooseInTerminalIfOffered(question, choice) else {
            return Self.leitstandPageChanged
        }
        // The next page of a dialog should reach the browser without waiting for the loop.
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            refreshCodexScreenActivity()
            CockpitLeitstand.shared.onDemand?()
        }
        return .done
    }

    /// "Passt" / "Noch kaputt" through the Mac's own verdict path, only for an issue that is in
    /// "Bitte prüfen" right now with the delivery the browser showed (`seen`): a verdict on an older
    /// candidate must not accept a newer one.
    private func leitstandVerdict(
        _ verdict: LeitstandVerdict, note: String?, for issue: BoardIssueReference, seen: String, actionID: UUID,
    ) async -> LeitstandCommandResult {
        guard Self.leitstandJudges(issue, seen: seen, in: CockpitBoardOverviewSource.shared.entries) else {
            return .rejected("target_gone", String(
                localized: "Das Issue steht inzwischen in einem anderen Stand.", bundle: .main,
            ))
        }
        let words = (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.count <= 8000 else { return Self.leitstandMalformed }
        let done = await CockpitBoardComposition.shared.submit(
            verdict == .passt ? .fits : .stillBroken,
            note: verdict == .kaputt ? BoardVerdictNote(text: words, imageJPEG: nil) : nil,
            for: issue, commandID: actionID,
        )
        return done ? .done : .failed("failed", String(
            localized: "Das Board hat das Urteil nicht angenommen. Prüfe die Verbindung am Mac.", bundle: .main,
        ))
    }

    static func leitstandJudges(_ issue: BoardIssueReference, seen: String, in entries: [BoardOverviewEntry]) -> Bool {
        entries.contains {
            $0.item.reference == issue && $0.item.column == .bittePruefen
                && CockpitBoardWaitingQuestions.questionID($0) == seen
        }
    }

    /// The same intake as the Mac's sheet and the iPhone; it checks text and repository itself.
    private func leitstandCapture(text: String, repository: String?) async -> LeitstandCommandResult {
        let result = await CockpitBoardIntake.shared.capture(text: text, repository: repository, source: .leitstand)
        let message = CockpitBoardIntakeTexts.message(for: result)
        switch result {
        case .created, .commented, .reopened, .createdNotOnBoard:
            return LeitstandCommandResult(state: .done, message: message)
        case .notConnected: return .rejected("target_gone", message)
        case .refused: return .rejected("malformed", message)
        case .failed: return .failed("failed", message)
        }
    }
}
