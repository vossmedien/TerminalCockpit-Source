import CockpitInboxFeature
import Foundation

/// The terminal a dialog's answers go into, as the walk needs it; the session's lifecycle in the app.
@MainActor
protocol DialogTerminal: AnyObject {
    var screen: String { get }
    func send(_ bytes: Data) throws
    func paste(_ text: String) throws
}

/// Answers a declared Claude dialog page by page with the card's collected answers, then submits it.
/// Uses only keys verified in a real pty (Claude Code 2.1.284 on 29.09., 2.1.296 on 13.10.2026): a
/// digit picks a single-choice option and moves on, a digit ticks a box, → ends a multi-select page,
/// the "Type something" digit focuses its text row, pasted words and Return answer with them, and on
/// the review page "Submit answers" sends all. Every key waits for its page and goes out only while
/// the screen still shows it and `isCurrent` holds; anything unexpected stops the walk, it never guesses.
@MainActor
struct TerminalDialogWalk {
    enum Outcome: Equatable {
        case submitted
        case stopped(String)
    }

    let dialog: QuestionDialog
    let answers: QuestionDialogAnswers
    let terminal: any DialogTerminal
    let isCurrent: () -> Bool
    var poll: Duration = .milliseconds(50)
    /// How long one page may take to appear; Claude redraws within a fraction of a second.
    var patience: Duration = .seconds(4)

    func run() async -> Outcome {
        for index in dialog.steps.indices.dropFirst(answers.start) {
            guard await wait(until: { page(on: $0) == .step(index) }) else {
                return .stopped("step \(index + 1) not on screen")
            }
            guard answers.answer(index).isGiven else { return .stopped("step \(index + 1) unanswered") }
            if let failure = await answer(step: index) {
                return .stopped(failure)
            }
        }
        // Several steps or a multi-select one end on the review; a single choice closes at once.
        guard await wait(until: { Self.submitChoice(on: $0) != nil || !ClaudeDialogGuard.isOpen(screen: $0) }) else {
            return .stopped("no review after the last step")
        }
        if let submit = Self.submitChoice(on: terminal.screen) {
            guard isCurrent(), Self.submitChoice(on: terminal.screen) == submit,
                  (try? terminal.send(TerminalChoicePage.keys(for: submit))) != nil
            else { return .stopped("submit not pressed") }
        }
        return await wait(until: { !ClaudeDialogGuard.isOpen(screen: $0) }) ? .submitted
            : .stopped("dialog still open after submitting")
    }

    func page(on screen: String) -> QuestionDialog.Page? {
        dialog.page(prompt: TerminalChoiceStep.prompt(in: screen), choices: TerminalChoicePage.card(on: screen).choices)
    }

    private func answer(step index: Int) async -> String? {
        let answer = answers.answer(index)
        if dialog.steps[index].multiSelect {
            return await tick(answer.options, step: index)
        }
        if answer.typed.isEmpty {
            guard let label = answer.options.first, let choice = choice(label),
                  press(choice, on: .step(index)) else { return "option of step \(index + 1) not pressed" }
            return nil
        }
        return await type(answer.typed, step: index)
    }

    /// Makes the page's ticks match the answer, then → ends the page keeping them.
    private func tick(_ wanted: [String], step index: Int) async -> String? {
        let boxes = TerminalChoiceParser.choices(in: terminal.screen).filter { $0.isCheckbox && !$0.isFreeTextEntry }
        let free = TerminalChoiceParser.multiSelectFreeText(in: terminal.screen)
        let options = boxes.filter { $0.number != free }
        // Every wanted label names its box first; nothing is toggled for a page the card cannot map.
        let resolved = wanted.map { Self.match($0, in: options) }
        guard !resolved.contains(nil) else { return "an option of step \(index + 1) is not on screen" }
        let numbers = Set(resolved.compactMap { $0?.number })
        for box in options {
            let want = numbers.contains(box.number)
            guard want != box.isChecked else { continue }
            guard press(box, on: .step(index)), await wait(until: { screen in
                TerminalChoiceParser.choices(in: screen).contains { $0.number == box.number && $0.isChecked == want }
            }) else { return "box \(box.number) of step \(index + 1) not ticked" }
        }
        guard press(.advance, on: .step(index)) else {
            return "step \(index + 1) not ended"
        }
        return nil
    }

    private func type(_ text: String, step index: Int) async -> String? {
        guard let row = TerminalChoicePage.card(on: terminal.screen).freeText else {
            return "step \(index + 1) takes no text"
        }
        if !TerminalChoiceParser.freeTextFieldHasFocus(in: terminal.screen) {
            guard press(row, on: .step(index)) else { return "text row of step \(index + 1) not opened" }
        }
        guard await wait(until: { page(on: $0) == .step(index) && TerminalChoiceParser.freeTextFieldHasFocus(in: $0) }),
              send(on: .step(index), { try terminal.paste(text) }),
              await wait(until: { Self.showsTyped(text, row: row.number, on: $0) }),
              send(on: .step(index), { try terminal.send(Data("\r".utf8)) })
        else { return "text of step \(index + 1) not entered" }
        return nil
    }

    /// The option's key, only while the page is still the one it belongs to. A digit never goes into
    /// a focused text row, where it would become part of the answer.
    private func press(_ choice: TerminalChoice, on expected: QuestionDialog.Page) -> Bool {
        let screen = terminal.screen
        let isAdvance = choice.number == TerminalChoice.advance.number
        guard isAdvance || !TerminalChoiceParser.freeTextFieldHasFocus(in: screen) else { return false }
        return send(on: expected) { try terminal.send(TerminalChoicePage.keys(for: choice)) }
    }

    private func send(on expected: QuestionDialog.Page, _ write: () throws -> Void) -> Bool {
        guard isCurrent(), page(on: terminal.screen) == expected else { return false }
        do { try write(); return true } catch { return false }
    }

    private func choice(_ label: String) -> TerminalChoice? {
        Self.match(label, in: TerminalChoiceParser.choices(in: terminal.screen).filter { !$0.isMetaOption })
    }

    /// The option on screen a declared label names: the same label, or, since the screen cuts a long
    /// label (80 characters), the one option whose shown start the label begins with.
    static func match(_ label: String, in options: [TerminalChoice]) -> TerminalChoice? {
        if let exact = options.first(where: { same(label, $0.plainLabel) }) {
            return exact
        }
        let cut = options.filter {
            let shown = QuestionDialog.comparable($0.plainLabel)
            return !shown.isEmpty && QuestionDialog.comparable(label).hasPrefix(shown)
        }
        return cut.count == 1 ? cut[0] : nil
    }

    private func wait(until condition: (String) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: patience)
        while ContinuousClock.now < deadline {
            guard isCurrent() else { return false }
            if condition(terminal.screen) {
                return true
            }
            do { try await Task.sleep(for: poll) } catch { return false }
        }
        return false
    }

    /// The review page's "Submit answers" option; a short tile may cut the page's title off.
    static func submitChoice(on screen: String) -> TerminalChoice? {
        let options = TerminalChoiceParser.choices(in: screen)
        guard options.count == 2, options[1].plainLabel.lowercased() == "cancel",
              options[0].plainLabel.lowercased() == "submit answers" else { return nil }
        return options[0]
    }

    static func same(_ label: String, _ shown: String) -> Bool {
        QuestionDialog.comparable(label) == QuestionDialog.comparable(shown)
    }

    /// The text row reads the typed words ("❯ 3. Apfelsaft"); the screen may cut a long answer.
    static func showsTyped(_ text: String, row: Int, on screen: String) -> Bool {
        guard let shown = TerminalChoiceParser.choices(in: screen).first(where: { $0.number == row })
        else { return false }
        let label = QuestionDialog.comparable(shown.plainLabel)
        return !label.isEmpty && QuestionDialog.comparable(text).hasPrefix(label)
    }
}
