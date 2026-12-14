import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature

/// A session's terminal as the dialog walk sees it.
@MainActor
private final class LifecycleDialogTerminal: DialogTerminal {
    let lifecycle: TerminalLifecycleController

    init(_ lifecycle: TerminalLifecycleController) {
        self.lifecycle = lifecycle
    }

    var screen: String {
        lifecycle.liveScreenText
    }

    func send(_ bytes: Data) throws {
        try lifecycle.send(bytes)
    }

    func paste(_ text: String) throws {
        try lifecycle.sendPastedText(text)
    }
}

extension CockpitRootView {
    /// Sends a whole dialog the card collected: every step in one go, then Claude's own submit. Once per
    /// question (in flight, answered), bound to the tile, process, account, thread and the user's typing
    /// as it was when the card was sent; the question resolves only when the dialog really closed.
    func submitDialog(_ question: CockpitQuestion, answers: QuestionDialogAnswers) async -> Bool {
        guard let dialog = question.dialog, answers.missing(in: dialog).isEmpty,
              !questionCenter.wasAnswered(question),
              let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning,
              let source = workspaceSessions.first(where: { $0.id == question.sessionID }),
              CockpitQuestionInFlight.ids.insert(question.id).inserted
        else { return false }
        defer { CockpitQuestionInFlight.ids.remove(question.id) }
        let processID = runtime.lifecycle.processIdentifier
        let inputGeneration = runtime.lifecycle.userInputGeneration
        let stillCurrent: @MainActor () -> Bool = {
            runtimeStore.runtime(for: question.sessionID) === runtime && runtime.lifecycle.isRunning
                && runtime.lifecycle.processIdentifier == processID
                && runtime.lifecycle.userInputGeneration == inputGeneration
                && workspaceSessions.contains { $0.id == source.id && $0.accountID == source.accountID
                    && $0.threadID == source.threadID && $0.permissions == source.permissions
                }
        }
        questionCenter.beginDelivery(question)
        defer { questionCenter.endDelivery(question, unsentText: nil); refreshQuestionsSoon() }
        // While Claude's hook waits on this dialog, its answer or nothing: no key goes out (TC#267).
        if let request = ClaudePermissionApprovals.shared.waitingRequest(for: question) {
            return submitHookAnswer(question, answers: answers, request: request) ?? false
        }
        let submitted = if isAPIQuestion(question) {
            await deliverAPIQuestionDialog(question, answers: answers, stillCurrent: stillCurrent)
        } else {
            await submitTerminalDialog(question, answers: answers, runtime: runtime, stillCurrent: stillCurrent)
        }
        guard submitted else { return false }
        CockpitOrchestrationLog.logger.notice("dialog in \(question.project, privacy: .public) submitted from the card")
        questionCenter.resolve(question)
        orchestration?.noteUserAnswered(sessionID: question.sessionID)
        settleJev(question, answer: answers.summary(in: dialog))
        return true
    }

    /// TC#267: an answer to Claude's AskUserQuestion while its PermissionRequest hook waits goes as ONE hook
    /// answer (`allow` + `updatedInput.answers`), never as keys into the menu. Nil when no hook waits on this
    /// dialog, so the screen's ways stay. A pick for one of several questions waits for the others' picks.
    func answerDialogThroughHook(_ question: CockpitQuestion, text: String, actionID: UUID) -> Bool? {
        guard question.route == .openOnly, !isAPIQuestion(question), let dialog = question.dialog,
              let request = ClaudePermissionApprovals.shared.waitingRequest(for: question) else { return nil }
        guard !CockpitQuestionInFlight.ids.contains(question.id) else {
            CockpitQuestionDelivery.note(actionID, CockpitQuestionDelivery.inFlightText, .handled)
            return false
        }
        guard let collected = collectHookAnswer(question, text: text, dialog: dialog, request: request.requestID)
        else {
            CockpitQuestionDelivery.note(actionID, Self.hookPickUnknownText)
            return false
        }
        guard case let .complete(answers) = collected else {
            // Kept, not delivered: an inbox attempt reads it as kept (TC#288); the question stays open.
            if case let .partial(open) = collected {
                CockpitInboxAnswerQueue.keptPick?.open = open
            }
            return true
        }
        CockpitQuestionInFlight.ids.insert(question.id)
        defer { CockpitQuestionInFlight.ids.remove(question.id) }
        questionCenter.beginDelivery(question)
        defer { questionCenter.endDelivery(question, unsentText: nil); refreshQuestionsSoon() }
        guard submitHookAnswer(question, answers: answers, request: request) == true else {
            CockpitQuestionDelivery.note(actionID, Self.hookNotAnsweredText)
            return false
        }
        return true
    }

    static let hookPickUnknownText = String(
        localized: """
        Die Antwort passt zu keiner Option des Dialogs. Bei mehreren Fragen je Frage eine Option („Frage: Option“) \
        oder eine Zeile je Frage; nichts gesendet.
        """,
        bundle: .main,
    )
    static let hookNotAnsweredText = String(
        localized: """
        Die Rückfrage ist in der Session schon beantwortet oder eine andere; nichts gesendet, nichts gedrückt.
        """,
        bundle: .main,
    )

    /// Nil when the answers do not cover the hook's questions. True when the hook's response is written for
    /// the call still open in the transcript, false otherwise; nothing is pressed either way.
    private func submitHookAnswer(
        _ question: CockpitQuestion, answers: QuestionDialogAnswers, request: ClaudePermissionRequest,
    ) -> Bool? {
        guard let dialog = question.dialog,
              let hookAnswers = ClaudePermissionApprovals.shared.hookAnswers(
                  request, from: answers, dialog: dialog, start: answers.start,
              ) else { return nil }
        guard ClaudePermissionApprovals.shared.respond(
            request, for: question.sessionID, decision: .allow, answers: hookAnswers,
            toolUseID: question.occurrenceID, directory: request.fileURL.deletingLastPathComponent(),
        ) else { return false }
        CockpitQuestionHookPicks.picks[request.requestID] = nil
        CockpitOrchestrationLog.logger.notice(
            "dialog in \(question.project, privacy: .public) answered through its hook",
        )
        questionCenter.resolve(question)
        orchestration?.noteUserAnswered(sessionID: question.sessionID)
        settleJev(question, answer: answers.summary(in: dialog))
        return true
    }

    private func submitTerminalDialog(
        _ question: CockpitQuestion, answers: QuestionDialogAnswers, runtime: WorkspaceSessionRuntime,
        stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        guard let dialog = question.dialog else { return false }
        let outcome = await TerminalDialogWalk(
            dialog: dialog, answers: answers, terminal: LifecycleDialogTerminal(runtime.lifecycle),
            isCurrent: stillCurrent,
        ).run()
        if case let .stopped(reason) = outcome {
            CockpitOrchestrationLog.logger.notice(
                "dialog in \(question.project, privacy: .public) not submitted: \(reason, privacy: .public)",
            )
        }
        return outcome == .submitted
    }

    /// An answer reached the session. One page of a dialog with more to come keeps its question: its
    /// next page or review with the submit must still show (13.10.2026); the dialog's closing ends it.
    func settleAnswered(_ question: CockpitQuestion) {
        if question.dialogContinues {
            questionCenter.noteInput(to: question.sessionID)
            refreshQuestionsSoon()
        } else {
            questionCenter.resolve(question)
        }
    }

    /// A pressed option moves the terminal on within a fraction of a second; the next page, the review
    /// or the closed dialog shows at once instead of with the loop's next tick (up to five seconds).
    func refreshQuestionsSoon() {
        let window = currentWindowID
        Task { @MainActor in
            for delay in [400, 1200] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard CockpitQuestionLoop.owns(window) else { return }
                refreshQuestionCenter()
            }
        }
    }
}
