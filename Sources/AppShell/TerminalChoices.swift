import Foundation

/// One option of a selection a CLI shows in its terminal ("❯ 1. Yes"), chosen by its number key.
struct TerminalChoice: Equatable, Hashable {
    let number: Int
    let label: String

    /// The pseudo option that ends a multi-select page ("Next"/"Submit" has no number on screen).
    static let advance = TerminalChoice(number: 0, label: String(localized: "Weiter", bundle: .main))

    /// The label without a multi-select checkbox ("[ ] Salat", "[✔] Salat" → "Salat"): the same
    /// option whether it is ticked or not.
    var plainLabel: String {
        guard label.hasPrefix("["), let close = label.firstIndex(of: "]"),
              label.distance(from: label.startIndex, to: close) <= 3
        else { return label }
        return label[label.index(after: close)...].trimmingCharacters(in: .whitespaces)
    }

    var isChecked: Bool {
        label.hasPrefix("[") && !label.hasPrefix("[ ]")
    }

    /// An option of a multi-select page: drawn with a check box.
    var isCheckbox: Bool {
        plainLabel != label
    }

    /// Claude's question dialog ends with "Type something." (its own text answer) and
    /// "Chat about this"; the card's answer field does both, so they are no buttons there.
    var isFreeTextEntry: Bool {
        plainLabel.lowercased().hasPrefix("type something")
    }

    var isMetaOption: Bool {
        isFreeTextEntry || plainLabel.lowercased().hasPrefix("chat about this")
    }
}

/// Reads the selection list Claude (AskUserQuestion, permission prompts) and Codex (approvals)
/// draw at the bottom of the screen. A list counts only with the cursor mark on one of its
/// options, so ordinary numbered output is never offered as buttons.
enum TerminalChoiceParser {
    private static let cursorMarks: Set<Character> = ["❯", "›", ">"]

    /// Native Codex input requests carry both a question counter and the submit footer.
    /// A completed numbered answer, or ordinary working output, is not a live dialog.
    static func codexInputQuestion(in screen: String) -> String? {
        codexInputStep(in: screen)?.question
    }

    /// The counter line ("Question 2/3 (2 unanswered)") and the question: two steps of one set may
    /// ask the same words, their counters differ.
    static func codexInputStep(in screen: String) -> (counter: String, question: String)? {
        let lines = screen.split(separator: "\n").suffix(40).map(String.init)
        guard let start = lines.lastIndex(where: {
            $0.range(of: #"^\s*Question \d+/\d+ \(\d+ unanswered\)\s*$"#, options: .regularExpression) != nil
        }), lines.suffix(from: start).contains(where: {
            $0.localizedCaseInsensitiveContains("enter to submit answer")
        }), !choices(in: lines[start...].joined(separator: "\n")).isEmpty else { return nil }
        let question = lines.dropFirst(start + 1).prefix { option(in: Substring($0)) == nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return question.isEmpty ? nil : (lines[start].trimmingCharacters(in: .whitespaces), question)
    }

    /// A card's option still stands: the screen shows the very list the card offered. A dialog
    /// that changed since (answered in the terminal, the next one open) takes no key from it.
    /// Compared without Claude's meta rows ("Type something", "Chat about this"), which the card
    /// leaves out, and without tick marks, which change as a multi-select page is filled in.
    /// `prompt` is the part the card was made for: another part with the same options (Ja/Nein on
    /// two pages of one dialog) takes no key from it. Nor does Claude's text field while it has
    /// the cursor: a digit would land in the answer text.
    static func stillOffers(
        _ choice: TerminalChoice, from offered: [TerminalChoice], screen: String, prompt: String? = nil,
    ) -> Bool {
        let current = choices(in: screen)
        // A multi-select page's text row may read "[✔] Brot" once typed into; it is no option.
        let freeText = multiSelectFreeText(in: screen)
        let key = { (option: TerminalChoice) in "\(option.number)|\(option.plainLabel)" }
        let options = { (list: [TerminalChoice]) in
            list.filter {
                !$0.isMetaOption && $0.number != TerminalChoice.advance.number && $0.number != freeText
            }.map(key)
        }
        guard !current.isEmpty, options(current) == options(offered) else { return false }
        if let prompt, TerminalChoiceStep.prompt(in: screen) != prompt {
            return false
        }
        // "Weiter" ends a multi-select page, from an option (→) or from its text field (↓, ⏎);
        // both verified live on 2.1.284.
        if choice.number == TerminalChoice.advance.number {
            return freeText != nil
        }
        // A single-select page's focused text field is left first (`TerminalChoicePage.keys(for:on:)`);
        // a multi-select page's text row takes no digit.
        guard freeText == nil || !freeTextFieldHasFocus(in: screen) else {
            return false
        }
        return current.contains { key($0) == key(choice) }
    }

    /// Claude's "Type something" row (right above "Chat about this") is a text field once the
    /// cursor is on it, typed into or not.
    static func freeTextFieldHasFocus(in screen: String) -> Bool {
        focusedFreeTextRow(in: screen) != nil
    }

    /// The number of Claude's text row while the cursor is in it, typed into or not.
    static func focusedFreeTextRow(in screen: String) -> Int? {
        // The last forty rows with text, like `choices`: a tall tile leaves empty rows below.
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false)
        let lastText = rows.lastIndex { !$0.allSatisfy(\.isWhitespace) } ?? -1
        let parsed = rows.prefix(lastText + 1).suffix(40).compactMap { option(in: $0) }
        guard let focused = parsed.last(where: \.1)?.0 else { return nil }
        if focused.isFreeTextEntry {
            return focused.number
        }
        guard let chat = parsed.last(where: { $0.0.plainLabel.lowercased().hasPrefix("chat about this") })?.0
        else { return nil }
        return focused.number == chat.number - 1 ? focused.number : nil
    }

    /// The dialog around a live selection: the lines above its first option (its question) down to
    /// the options' descriptions, without the status line below. YOLO reads it whole, as the user
    /// would: "Ja" can stand for a deploy that only its description names.
    static func dialogText(in screen: String) -> String? {
        if let grant = ClaudeComputerUsePrompt.dialog(in: screen) {
            return grant.prompt
        }
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !choices(in: screen).isEmpty,
              let first = rows.lastIndex(where: { line in
                  option(in: Substring(line)).map { $0.0.number == 1 } ?? false
              })
        else { return nil }
        var end = first
        for index in first ..< min(rows.count, first + 40) {
            let line = rows[index].trimmingCharacters(in: .whitespaces)
            if index > first, line.hasPrefix("─") || line.hasPrefix("╰") {
                break
            }
            end = index
        }
        return rows[max(0, first - 8) ... end].joined(separator: "\n")
    }

    /// A multi-select page (options with check boxes and a "Next"/"Submit" row without a number):
    /// the number of its "Type something" row, from which Down reaches that row.
    /// The text row is the option right above the unnumbered Next/Submit row: found by its place,
    /// since it reads "[✔] Brot" once typed into. Any "Next" elsewhere makes no multi-select page.
    static func multiSelectFreeText(in screen: String) -> Int? {
        let rows = screen.split(separator: "\n").map(String.init)
        guard let next = rows.lastIndex(where: isNextRow) else { return nil }
        let above = rows[max(0, next - 3) ..< next].compactMap { option(in: Substring($0))?.0 }
        guard let freeText = above.last else { return nil }
        let options = choices(in: screen).filter { !$0.isMetaOption && $0.number != freeText.number }
        guard !options.isEmpty, options.allSatisfy(\.isCheckbox) else { return nil }
        return freeText.number
    }

    static func isNextRow(_ row: String) -> Bool {
        let text = row.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "❯›> "))
        return ["next", "submit"].contains(text.lowercased())
    }

    /// The cursor stands on the Next/Submit row: Enter ends the page.
    static func cursorOnNextRow(in screen: String) -> Bool {
        screen.split(separator: "\n").contains { row in
            let trimmed = row.trimmingCharacters(in: .whitespaces)
            return trimmed.first.map(cursorMarks.contains) == true && isNextRow(trimmed)
        }
    }

    /// The lines right above a live selection list: what the CLI asks (a permission prompt, an
    /// approval, a choice). `nil` without a list.
    static func selectionPrompt(in screen: String) -> String? {
        // Only a live list is a selection: prose naming "Submit" beside an arrow is none, and a
        // dialog whose list is out of view has its own notice.
        if let grant = ClaudeComputerUsePrompt.dialog(in: screen) {
            return grant.prompt
        }
        guard !choices(in: screen).isEmpty else { return nil }
        if let goal = TerminalChoiceStep.codexGoalResumePrompt(in: screen) {
            return goal
        }
        if let page = TerminalChoicePage.dialogPrompt(in: screen) {
            return page
        }
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = rows.lastIndex(where: { line in
            option(in: Substring(line)).map { $0.0.number == 1 } ?? false
        }) else { return nil }
        let above = rows[..<first].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " │╭╮╰╯─")) }
            .filter { !$0.isEmpty }.suffix(3)
        // A redraw can leave a stub of Codex's status line above the list ("• Wo" of "• Working");
        // it is no question. A list under such stubs only is still a selection, named by its options.
        let prompt = above.filter { !isStatusStub($0) }.joined(separator: "\n")
        if prompt.isEmpty, !above.isEmpty {
            return choices(in: screen).filter { !$0.isMetaOption }.map(\.plainLabel).joined(separator: " · ")
        }
        return prompt.isEmpty ? nil : String(prompt.suffix(400))
    }

    /// Codex's "• Working" status line, whole or partly drawn ("• Wo"). Only this exact shape: a
    /// short command such as `pwd` in an approval is what the user approves.
    static func isStatusStub(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("• ") else { return false }
        let rest = trimmed.dropFirst(2)
        return rest.count >= 2 && ("Working".hasPrefix(rest) || rest.hasPrefix("Working ("))
    }

    static func choices(in screen: String) -> [TerminalChoice] {
        // Claude's Computer Use grant draws its options without numbers; the card numbers them.
        if let grant = ClaudeComputerUsePrompt.dialog(in: screen) {
            return grant.choices
        }
        // A tall tile draws a short program at its top and leaves the rows below empty; the last
        // forty rows with text count, not the last forty rows of the screen.
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false)
        let lastText = rows.lastIndex { !$0.allSatisfy(\.isWhitespace) } ?? -1
        let lines = rows.prefix(lastText + 1).suffix(40)
        var block: [TerminalChoice] = []
        var hasCursor = false
        var result: [TerminalChoice] = []
        for line in lines {
            guard let (choice, cursor) = option(in: line) else {
                continue
            }
            if choice.number == 1 {
                if hasCursor, block.count >= 2 {
                    result = block
                }
                block = [choice]
                hasCursor = cursor
            } else if choice.number == (block.last?.number ?? 0) + 1 {
                block.append(choice)
                hasCursor = hasCursor || cursor
            }
        }
        if hasCursor, block.count >= 2 {
            result = block
        }
        return result
    }

    /// "❯ 2. Label" or "  3. Label" → the option and whether the cursor is on it.
    private static func option(in line: Substring) -> (TerminalChoice, Bool)? {
        var rest = line.drop { $0 == " " || $0 == "│" }
        var cursor = false
        if let first = rest.first, cursorMarks.contains(first) {
            cursor = true
            rest = rest.dropFirst().drop { $0 == " " }
        }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 2, let number = Int(digits) else { return nil }
        rest = rest.dropFirst(digits.count)
        guard rest.first == "." else { return nil }
        var label = rest.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: " │"))
        if let descriptionColumn = label.range(of: #"\s{2,}"#, options: .regularExpression) {
            label = String(label[..<descriptionColumn.lowerBound])
        }
        guard !label.isEmpty else { return nil }
        return (TerminalChoice(number: number, label: String(label.prefix(80))), cursor)
    }
}
