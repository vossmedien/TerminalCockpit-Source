import CockpitInboxFeature
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// A typed answer to a selection: its free-text option opens the dialog's own text field, the
    /// text goes in and Return submits it. Answered once the selection is gone from the screen.
    /// Each refusal names its reason (`CockpitQuestionDelivery`), so a sender never sees a bare failure.
    func deliverDialogFreeText(
        _ question: CockpitQuestion, text: String, actionID: UUID? = nil,
        stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        guard stillCurrent(), let choice = question.freeTextChoice,
              let lifecycle = runtimeStore.runtime(for: question.sessionID)?.lifecycle, lifecycle.isRunning
        else { return false }
        let before = lifecycle.liveScreenText
        if let refusal = Self.freeTextRefusal(question, choice: choice, on: before) {
            CockpitQuestionDelivery.note(actionID, refusal)
            return false
        }
        // A key the user pressed in the tile meanwhile (↑ onto another option) ends the Cockpit's typing.
        let generation = lifecycle.userInputGeneration
        let bound = {
            stillCurrent() && lifecycle.isRunning
                && self.runtimeStore.runtime(for: question.sessionID)?.lifecycle === lifecycle
                && lifecycle.userInputGeneration == generation
        }
        let refusal = await Self.typeFreeText(
            text, into: lifecycle, choice: choice, page: DialogPage(screen: before, question: question), bound: bound,
        )
        if let refusal {
            CockpitQuestionDelivery.note(actionID, refusal)
            return false
        }
        return true
    }

    /// How far the words got decides what the sender hears: nothing typed, the page changed, the words
    /// in the field without Return (Return named only while the field visibly holds them), or Return
    /// sent without the dialog moving on. Nil once the dialog took the answer.
    private static func typeFreeText(
        _ text: String, into lifecycle: TerminalLifecycleController, choice: TerminalChoice, page: DialogPage,
        bound: @MainActor () -> Bool,
    ) async -> String? {
        var typed = false
        // From the first key on, an inbox answer's attempt is never repeated (TC#133).
        CockpitInboxAnswerQueue.typingProbe?.mayHaveSent = true
        do {
            // The field may have the cursor already; a digit would then be part of the answer.
            if !TerminalChoiceParser.freeTextFieldHasFocus(in: lifecycle.liveScreenText) {
                try lifecycle.send(Data(String(choice.number).utf8))
                try await Task.sleep(for: .milliseconds(600))
            }
            guard bound(), page.stillShows(lifecycle.liveScreenText, typed: nil) else {
                return CockpitQuestionDelivery.questionChangedText
            }
            typed = true
            try lifecycle.sendPastedText(text)
            // TC#188: a long answer shows in the field only after a while; Return waits for the words.
            var looks = 0
            while true {
                try await Task.sleep(for: .milliseconds(400))
                looks += 1
                let screen = lifecycle.liveScreenText
                guard bound() else { return strandedReason(text, choice: choice, on: screen) }
                // Return chooses the row under the cursor: only the text row holding these words may take it.
                let holds = DialogPage.focusedRowHolds(text, choice: choice, on: screen)
                    && page.stillShows(screen, typed: text)
                switch InboxAnswerSubmit.next(fieldHoldsWords: holds, dialogOpen: true, returnsSent: 0, looks: looks) {
                case .look: continue
                case .submit: break
                default: return strandedReason(text, choice: choice, on: screen)
                }
                break
            }
            try lifecycle.send(Data("\r".utf8))
        } catch {
            return typed ? strandedReason(text, choice: choice, on: lifecycle.liveScreenText) : freeTextNotTypedText
        }
        return await confirmReturn(text, choice: choice, lifecycle: lifecycle, bound: bound)
    }

    /// Return is only worth naming while the focused text row visibly holds the words.
    private static func strandedReason(_ text: String, choice: TerminalChoice, on screen: String) -> String {
        DialogPage.focusedRowHolds(text, choice: choice, on: screen) ? freeTextStrandedText : freeTextUnsentText
    }

    /// Taken once the focused text row no longer holds the words: the dialog closed, or its next
    /// question (whose own field is empty) or its review is on screen. Its own evidence, not the
    /// page match before Return: a next step with the same options and its question out of view
    /// read as this page and a taken answer as undelivered.
    static func fieldTookWords(
        _ text: String, choice: TerminalChoice, screen: @MainActor () -> String,
    ) async throws -> Bool {
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(500))
            if tookWords(text, choice: choice, on: screen()) {
                return true
            }
        }
        return false
    }

    static func tookWords(_ text: String, choice: TerminalChoice, on screen: String) -> Bool {
        !ClaudeDialogGuard.isOpen(screen: screen) || !DialogPage.focusedRowHolds(text, choice: choice, on: screen)
    }

    /// Why the field cannot take the words now, or nil when it can.
    static func freeTextRefusal(_ question: CockpitQuestion, choice: TerminalChoice, on screen: String) -> String? {
        // Answered in the terminal meanwhile: the key and the text would become a new message.
        guard showsFreeTextChoice(choice, on: screen) else {
            let typed = TerminalChoiceParser.focusedFreeTextRow(in: screen) == choice.number
            return typed ? freeTextOccupiedText : freeTextMissingText
        }
        // Only the page the question was made for; a later page would take the words. Its options
        // and its declared step bind the page, so a prompt shortened by scrolling cannot match another.
        let page = DialogPage(screen: screen, question: question)
        guard page.options == DialogPage.options(of: question), page.showsDeclaredStep(on: screen),
              question.choicePrompt == nil || samePrompt(page.prompt, question.choicePrompt)
        else { return CockpitQuestionDelivery.questionChangedText }
        return nil
    }

    static func showsFreeTextChoice(_ choice: TerminalChoice, on screen: String) -> Bool {
        TerminalChoiceParser.choices(in: screen).contains { $0 == choice }
    }

    /// Two reads of one question's words. A small tile scrolls the question's first rows away while
    /// the dialog grows: the cursor's footer hint takes a row, typed words wrap over more (vsmBooking,
    /// 19.10.2026: the prompt shrank to its tail after the paste, Return never went out and the words
    /// stayed in the field). A tail that is left still is the same question when it is long enough to
    /// tell questions apart; a short ending ("deployen?") is not.
    nonisolated static func samePrompt(_ current: String?, _ asked: String?) -> Bool {
        guard let current, let asked else { return current == asked }
        if current == asked {
            return true
        }
        let (short, long) = current.count < asked.count ? (current, asked) : (asked, current)
        return short.count >= minimumPromptTail && long.hasSuffix(short)
    }

    nonisolated static let minimumPromptTail = 40

    /// The page an answer is typed into, told apart by its options (without the text row, which
    /// shows the typed words), its declared step where Claude declared the dialog, and its question,
    /// which may scroll out of a small tile entirely while the words are typed. Ceiling: a next
    /// undeclared page with the very same options whose question is out of view reads as this one.
    struct DialogPage {
        let options: [String]
        let prompt: String?
        let dialog: QuestionDialog?
        let step: QuestionDialog.Page?

        init(screen: String, question: CockpitQuestion? = nil) {
            options = Self.options(on: screen)
            prompt = TerminalChoiceStep.prompt(in: screen)
            dialog = question?.dialog
            step = question?.dialogPage
        }

        /// Read only after the Cockpit's own keys. Typed words that scroll the list's first option away
        /// too leave no parsable list: then the dialog's frame and the typed words themselves must show.
        func stillShows(_ screen: String, typed: String?) -> Bool {
            let current = Self.options(on: screen)
            let asked = TerminalChoiceStep.prompt(in: screen)
            if current.isEmpty {
                guard let typed, asked == nil, TerminalChoicePage.showsDialogFrame(in: screen) else { return false }
                return Self.showsTyped(typed, on: screen)
            }
            guard current == options, showsDeclaredStep(on: screen) else { return false }
            return asked == nil || CockpitRootView.samePrompt(asked, prompt)
        }

        /// A declared dialog's step on screen, where the screen names one, is the page's own step.
        func showsDeclaredStep(on screen: String) -> Bool {
            guard let dialog, let step else { return true }
            let now = dialog.page(
                prompt: TerminalChoiceStep.prompt(in: screen), choices: TerminalChoiceParser.choices(in: screen),
            )
            return now.map { $0 == step } ?? true
        }

        /// The cursor stands on the dialog's text row, and that field begins with these words. The
        /// field spans its continuation rows down to the frame's rule: typed line breaks and wrapping
        /// put the words' beginning over several rows ("Nein." / "Erst Backup …", real pty 2.1.303).
        static func focusedRowHolds(_ text: String, choice: TerminalChoice, on screen: String) -> Bool {
            guard TerminalChoiceParser.focusedFreeTextRow(in: screen) == choice.number else {
                return scrolledFieldHolds(text, choice: choice, on: screen)
            }
            let marks = CharacterSet(charactersIn: "❯›>")
            let rows = screen.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = rows.lastIndex(where: { row in
                row.unicodeScalars.first.map(marks.contains) == true
                    && row.dropFirst().trimmingCharacters(in: .whitespaces).hasPrefix("\(choice.number).")
            }) else { return false }
            let field = rows[first...].enumerated().prefix { offset, row in
                offset == 0 || !(row.isEmpty || row.hasPrefix("─") || row.hasPrefix("╰")
                    || row.range(of: #"^[❯›>]?\s*\d{1,2}\."#, options: .regularExpression) != nil)
            }.map(\.element).joined(separator: " ")
            let start = String(collapse(text).prefix(12))
            return !start.isEmpty && collapse(field).contains(start)
        }

        /// A long answer scrolls the text row itself out of a small tile: Claude then draws only the field's
        /// last rows above the frame's rule, "Chat about this" below it and its scroll mark ("↑ 16 more
        /// lines"); no row carries the cursor. The field ending in these words is the text row still focused
        /// (real pty, Claude Code 2.1.332, 14×60: 876 characters stayed "getippt, aber nicht abgeschickt",
        /// TC#147). A cursor on any shown row, another row number or no scroll mark is not this field.
        static func scrolledFieldHolds(_ text: String, choice: TerminalChoice, on screen: String) -> Bool {
            let rows = screen.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let optionRow = #"^[❯›>]?\s*\d{1,2}\."#
            let focusedRow = #"^[❯›>]\s*\d{1,2}\."#
            guard !rows.contains(where: { $0.range(of: focusedRow, options: .regularExpression) != nil }),
                  rows.contains(where: { $0.range(of: #"^↑ \d+ more lines?$"#, options: .regularExpression) != nil }),
                  let chat = rows.lastIndex(where: {
                      $0.range(of: #"^\#(choice.number + 1)\.\s+Chat about this"#, options: .regularExpression) != nil
                  }),
                  let rule = rows[..<chat].lastIndex(where: { !$0.isEmpty }), rows[rule].hasPrefix("─")
            else { return false }
            let field = rows[..<rule].reversed().prefix { row in
                !(row.isEmpty || row.hasPrefix("─") || row.hasPrefix("╰")
                    || row.range(of: optionRow, options: .regularExpression) != nil)
            }
            let end = String(squeezed(text).suffix(24))
            return !end.isEmpty && squeezed(field.reversed().joined()).hasSuffix(end)
        }

        private static func collapse(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        private static func squeezed(_ value: String) -> String {
            value.filter { !$0.isWhitespace }
        }

        /// The typed words on screen, wrapped rows read as one line: their beginning, or their end where a
        /// long answer scrolled its beginning out of a small tile (TC#147).
        static func showsTyped(_ text: String, on screen: String) -> Bool {
            let start = String(collapse(text).prefix(24))
            guard !start.isEmpty else { return false }
            return collapse(screen).contains(start) || squeezed(screen).contains(String(squeezed(text).suffix(24)))
        }

        /// The question's own options, as its card took them from the screen.
        static func options(of question: CockpitQuestion) -> [String] {
            question.choices.filter { !$0.isMetaOption && $0.number != TerminalChoice.advance.number }
                .map { "\($0.number)|\($0.plainLabel)" }
        }

        static func options(on screen: String) -> [String] {
            TerminalChoiceParser.choices(in: screen).filter { !$0.isMetaOption && !isTypedRow($0, on: screen) }
                .map { "\($0.number)|\($0.plainLabel)" }
        }

        /// Claude's text row while it holds typed words: no "Type something" label any more.
        private static func isTypedRow(_ choice: TerminalChoice, on screen: String) -> Bool {
            TerminalChoiceParser.focusedFreeTextRow(in: screen) == choice.number
        }
    }

    static let freeTextMissingText = String(
        localized: """
        Der Dialog zeigt gerade kein Freitextfeld; bitte eine angebotene Option wählen oder die Session öffnen.
        """,
        bundle: .main,
    )
    static let freeTextOccupiedText = String(
        localized: """
        Im Freitextfeld des Dialogs steht schon Text; nichts getippt. Bitte in der Session prüfen \
        oder eine angebotene Option wählen.
        """,
        bundle: .main,
    )
    static let freeTextUnconfirmedText = String(
        localized: "Der Dialog hat die Antwort nach Return nicht erkennbar übernommen; bitte in der Session prüfen.",
        bundle: .main,
    )
    static let freeTextNotTypedText = String(
        localized: "Die Antwort konnte nicht in den Dialog getippt werden; nichts getippt.",
        bundle: .main,
    )
    static let freeTextUnsentText = String(
        localized: "Der Text wurde in den Dialog getippt, aber nicht abgeschickt; bitte in der Session prüfen.",
        bundle: .main,
    )
    static let freeTextStrandedText = String(
        localized: """
        Der Text steht im Freitextfeld des Dialogs, wurde aber nicht abgeschickt. Bitte in der Session \
        prüfen und mit Return bestätigen.
        """,
        bundle: .main,
    )
}
