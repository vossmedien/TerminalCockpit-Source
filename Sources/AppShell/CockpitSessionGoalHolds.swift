import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// Why a tile held an API goal: the receipt names it instead of claiming the goal was set.
enum SessionGoalInputHold: Equatable {
    case draft, typing, dialog, busy

    static func classify(_ error: Error, typedRecently: Bool) -> Self {
        switch error {
        case is ClaudeDialogOpenError: .dialog
        case is ClaudeUserTypingError: typedRecently ? .typing : .draft
        default: .busy
        }
    }

    var reason: String {
        switch self {
        case .draft: "draft_in_input"
        case .typing: "user_typing"
        case .dialog: "dialog_open"
        case .busy: "input_busy"
        }
    }

    func lines(label: String, dialog: SessionDialogSummary?) -> [String] {
        switch self {
        case .draft:
            [
                String(localized: "\(label): Ziel nicht eingegeben – Entwurf im Eingabefeld.", bundle: .main),
                String(localized: "Mit discard_draft verwirft das Cockpit den Entwurf.", bundle: .main),
                Self.stored,
            ]
        case .typing:
            [
                String(localized: "\(label): Ziel nicht eingegeben – in der Kachel wird getippt.", bundle: .main),
                Self.stored,
            ]
        case .dialog:
            [
                String(
                    localized: "\(label): Ziel nicht eingegeben – offene Auswahlfrage: \(Self.describe(dialog))",
                    bundle: .main,
                ),
                String(localized: "Mit cockpit_session_answer und einer Optionsnummer beantworten.", bundle: .main),
                Self.stored,
            ]
        case .busy:
            [
                String(localized: "\(label): Ziel nicht eingegeben – Eingabe belegt oder nicht bereit.", bundle: .main),
                Self.stored,
            ]
        }
    }

    private static var stored: String {
        String(localized: "Das Ziel bleibt für den Goal-Treiber gespeichert.", bundle: .main)
    }

    static func describe(_ dialog: SessionDialogSummary?) -> String {
        guard let dialog else { return "?" }
        let prompt = dialog.prompt.map { "„\($0)“ " } ?? ""
        return prompt + dialog.options.joined(separator: " · ")
    }
}

/// A draft goes only on the caller's explicit request, and never while someone types right now.
enum GoalDraftDiscard {
    static func shouldDiscard(requested: Bool, hasDraft: Bool, typedRecently: Bool) -> Bool {
        requested && hasDraft && !typedRecently
    }
}

extension CockpitRootView {
    /// Sets an API goal in a running tile; a tile that held it gets a `blocked` receipt with its reason.
    func applyRunningSessionGoal(
        _ request: CockpitInboxFeature.SessionGoalRequest, session: WorkspaceSession, label: String,
        inbox: DelegationInbox,
    ) async {
        var lines: [String] = []
        if request.discardDraft == true {
            lines.append(discardGoalDraft(session, requestID: request.id, label: label))
        }
        do {
            guard case let .heldByTile(error) = try await setSessionGoal(request.goal, in: session) else {
                lines.append(String(localized: "\(label): Ziel gesetzt.", bundle: .main))
                return await persistRuntimeControlResult(
                    .init(requestID: request.id, applied: 1, total: 1, lines: lines), inbox: inbox,
                )
            }
            let lastKey = runtimeStore.runtime(for: session.id)?.lifecycle.lastUserKeystroke
            let hold = SessionGoalInputHold.classify(error, typedRecently: ClaudeUserInput.typedRecently(lastKey))
            let dialog = hold == .dialog ? openDialogSummary(session.id) : nil
            lines += hold.lines(label: label, dialog: dialog)
            await persistRuntimeControlResult(
                .init(
                    requestID: request.id, applied: 0, total: 1, lines: lines, phase: .blocked,
                    reason: hold.reason, dialog: dialog,
                ),
                inbox: inbox,
            )
        } catch {
            lines.append("\(label): \(error.localizedDescription)")
            await persistRuntimeControlResult(
                .init(requestID: request.id, applied: 0, total: 1, lines: lines), inbox: inbox,
            )
        }
    }

    /// Empties the tile's input line through the same edit as "Eingabe leeren"; logged with its request.
    private func discardGoalDraft(_ session: WorkspaceSession, requestID: String, label: String) -> String {
        guard session.isClaudeSession, let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle else {
            return String(localized: "\(label): Entwurf nicht verworfen – nur in Claude-Kacheln.", bundle: .main)
        }
        let typedRecently = ClaudeUserInput.typedRecently(lifecycle.lastUserKeystroke)
        guard GoalDraftDiscard.shouldDiscard(
            requested: true, hasDraft: claudeUserIsTyping(session.id), typedRecently: typedRecently,
        ) else {
            return typedRecently
                ? String(localized: "\(label): Entwurf nicht verworfen – es wird getippt.", bundle: .main)
                : String(localized: "\(label): Kein Entwurf im Eingabefeld.", bundle: .main)
        }
        let discarded = lifecycle.performInputEdit(.clearInput)
        let tile = session.id.rawValue.uuidString
        CockpitOrchestrationLog.logger.notice(
            "goal \(requestID, privacy: .public) discard_draft in \(tile, privacy: .public): \(discarded)",
        )
        return discarded
            ? String(localized: "\(label): Entwurf auf ausdrücklichen Wunsch verworfen.", bundle: .main)
            : String(localized: "\(label): Entwurf konnte nicht verworfen werden.", bundle: .main)
    }

    /// The selection a tile holds open: its recognized question, else what the screen shows.
    func openDialogSummary(_ sessionID: SessionID) -> SessionDialogSummary? {
        if let question = openDialogQuestion(sessionID) {
            let options = question.choices.isEmpty
                ? question.nativeOptions.enumerated().map { "\($0.offset + 1) \($0.element)" }
                : (question.declaredStep?.naming(question.choices) ?? question.choices)
                .map { "\($0.number) \($0.label)" }
            return .init(
                prompt: question.choicePrompt ?? question.question, options: options,
                id: dialogBinding(sessionID).map { CockpitSessionDialogIdentity.token(question, binding: $0) },
            )
        }
        let screen = runtimeStore.runtime(for: sessionID)?.lifecycle.liveScreenText ?? ""
        let card = TerminalChoicePage.card(on: screen)
        guard !card.choices.isEmpty else { return nil }
        // A declared dialog the question list lost still names its labels in full (TC#147).
        let step = workspaceSessions.first { $0.id == sessionID }.flatMap(visibleClaudeDialog)?.declaredStep
        let choices = step?.naming(card.choices) ?? card.choices
        return .init(prompt: card.prompt, options: choices.map { "\($0.number) \($0.label)" })
    }

    /// The one question with options open in the tile right now; nil when there is none or more than
    /// one. The question center is only as fresh as its last loop tick, which can lag minutes behind a
    /// busy main actor (20.10.2026). Its page is therefore read again from the live screen, and a
    /// Claude dialog whose AskUserQuestion call is no longer the pending one counts as closed: a stale
    /// entry would otherwise give its id to the successor dialog, whose "Submit answers" page can look
    /// exactly the same.
    func openDialogQuestion(_ sessionID: SessionID) -> CockpitQuestion? {
        let open = withTerminalChoices(
            Self.oneCompanionQuestionPerDialog(questionCenter.all.filter { $0.sessionID == sessionID }),
        ).map(withClippedDialogList).filter { question in
            switch question.route {
            case .codexAsync: !question.nativeOptions.isEmpty
            case .openOnly, .terminal:
                (!question.choices.isEmpty || isAPIQuestion(question)) && claudeDialogIsPending(question)
            default: false
            }
        }
        return open.count == 1 ? open[0] : nil
    }

    /// A Claude dialog read from the transcript names its AskUserQuestion call; only that call's
    /// dialog is still open once the monitor reports the same pending call.
    private func claudeDialogIsPending(_ question: CockpitQuestion) -> Bool {
        Self.dialogIsPending(
            question,
            isClaude: workspaceSessions.first(where: { $0.id == question.sessionID })?.isClaudeSession == true,
            pendingCall: ClaudeActivityMonitor.shared.attention[question.sessionID]?.dialogOccurrenceID,
        )
    }

    static func dialogIsPending(_ question: CockpitQuestion, isClaude: Bool, pendingCall: String?) -> Bool {
        guard isClaude, question.route == .openOnly, let occurrence = question.occurrenceID else { return true }
        return pendingCall == occurrence
    }

    /// A declared Claude dialog whose list the tile cuts off takes its options from the declaration
    /// (`ClippedDialogList`): a tile out of view reattaches at 80×25 and no longer shows row 1.
    private func withClippedDialogList(_ question: CockpitQuestion) -> CockpitQuestion {
        guard question.choices.isEmpty, question.route == .openOnly, question.occurrenceID != nil,
              !isAPIQuestion(question), let step = question.dialog?.steps.first,
              let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning,
              let choices = ClippedDialogList.choices(of: question.dialog, on: runtime.lifecycle.liveScreenText)
        else { return question }
        var question = question
        question.choices = choices
        question.choicePrompt = step.question
        return question
    }

    /// Presses a declared option of a dialog whose list the tile cuts off; nil while the screen shows
    /// the whole list or no such dialog, so the caller keeps its own press and its guards.
    func pressInClippedDialog(_ question: CockpitQuestion, _ choice: TerminalChoice) -> Bool? {
        guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning
        else { return nil }
        let screen = runtime.lifecycle.liveScreenText
        guard let offered = ClippedDialogList.choices(of: question.dialog, on: screen) else { return nil }
        guard claudeDialogIsPending(question), offered.contains(choice) else { return false }
        return CockpitQuestionChoiceSending.send(
            TerminalChoicePage.keys(for: choice, on: screen), isCurrent: { true }, submit: runtime.lifecycle.send,
        )
    }
}

/// The one page of a declared Claude dialog (`AskUserQuestion`, single choice) whose list does not fit
/// the tile: the screen shows the dialog's end, the transcript declares every row. The screen still
/// decides. It must show the footer and no tab bar, then unbroken from some option down to the end:
/// each option with its declared label and the first row of its declared description, the untyped
/// text row and "Chat about this" at the declared numbers. Anything else (several pages, ticks, a
/// label wider than the tile, a row that reads otherwise) is no clipped list and takes no key.
enum ClippedDialogList {
    static func choices(of dialog: QuestionDialog?, on screen: String) -> [TerminalChoice]? {
        guard let dialog, dialog.steps.count == 1, let step = dialog.steps.first, !step.multiSelect,
              step.options.count >= 2, TerminalChoiceParser.choices(in: screen).isEmpty else { return nil }
        let rows = screen.split(separator: "\n").suffix(40).map { $0.trimmingCharacters(in: .whitespaces) }
        guard rows.contains(where: { $0.hasPrefix("Enter to select ·") }),
              !rows.contains(where: TerminalChoiceStep.isTabBar) else { return nil }
        let count = step.options.count
        var shown: [Int] = []
        var description: Int?
        for (index, row) in rows.enumerated() where index != description {
            guard let (number, label) = numbered(row) else { continue }
            let below = rows.dropFirst(index + 1).first ?? ""
            guard let detailRows = reads(number, label, below: below, in: step.options) else { return nil }
            description = detailRows > 0 ? index + 1 : description
            shown.append(number)
        }
        // Cut off from above: the rows in view run unbroken, once each, down to the dialog's last one.
        guard let first = shown.first, first <= count, shown == Array(first ... count + 2) else { return nil }
        return step.options.enumerated().map { TerminalChoice(number: $0.offset + 1, label: $0.element.label) }
    }

    /// "❯ 2. Label" or "  3. Label": the row's number and its label.
    private static func numbered(_ row: String) -> (Int, String)? {
        var rest = row.drop { $0 == " " || $0 == "│" }
        if let first = rest.first, "❯›>".contains(first) {
            rest = rest.dropFirst().drop { $0 == " " }
        }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 2, let number = Int(digits),
              rest.dropFirst(digits.count).first == "." else { return nil }
        let label = rest.dropFirst(digits.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: " │"))
        return label.isEmpty ? nil : (number, label)
    }

    /// How many rows below belong to the row (its description), nil unless the row reads as declared
    /// at its number: the whole label on one row without a tick box, then its description's first row.
    private static func reads(_ number: Int, _ label: String, below: String, in options: [QuestionDialog.Option])
        -> Int? {
        guard options.indices.contains(number - 1) else {
            let meta = number == options.count + 1 ? "type something" : "chat about this"
            return number > options.count && number <= options.count + 2 && label.lowercased().hasPrefix(meta)
                ? 0 : nil
        }
        let option = options[number - 1], text = QuestionDialog.comparable(label)
        guard !label.hasPrefix("["), !text.isEmpty, text == QuestionDialog.comparable(option.label) else { return nil }
        guard let detail = option.detail.map(QuestionDialog.comparable), !detail.isEmpty else { return 0 }
        let shown = QuestionDialog.comparable(below)
        return !shown.isEmpty && detail.hasPrefix(shown) ? 1 : nil
    }
}
