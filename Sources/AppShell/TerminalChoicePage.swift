import Foundation

/// One page of a Claude question dialog as the terminal shows it, and the keys that answer it.
/// Keys observed on Claude Code 2.1.284 in a real terminal (29.09.2026): a digit picks an option
/// of a single-select page and moves on, a digit ticks an option of a multi-select page, → ends a
/// multi-select page keeping its ticks, and on the review page 1 submits.
enum TerminalChoicePage {
    /// Which page is on screen: its question and its options, without tick marks. A card, the
    /// iPhone and a notification carry it, and a press goes out only while it still holds.
    /// Built from the same options a card offers, so the iPhone's page and the screen's agree
    /// also while a multi-select page's text row holds typed words.
    static func key(in screen: String) -> String? {
        let card = card(on: screen)
        guard !card.choices.isEmpty else { return nil }
        return key(prompt: card.prompt, options: card.choices)
    }

    static func key(prompt: String?, options: [TerminalChoice]) -> String {
        let labels = options.filter { $0.number != TerminalChoice.advance.number && !$0.isMetaOption }
            .map { "\($0.number).\($0.plainLabel)" }
        return ([prompt ?? ""] + labels).joined(separator: "|")
    }

    /// What a card offers for the page on screen: the options without Claude's meta rows and
    /// without a multi-select page's text row, "Weiter" there, the text option elsewhere.
    static func card(on screen: String) -> (choices: [TerminalChoice], freeText: TerminalChoice?, prompt: String?) {
        let all = TerminalChoiceParser.choices(in: screen)
        let prompt = all.isEmpty ? nil : TerminalChoiceStep.prompt(in: screen)
        if let freeText = TerminalChoiceParser.multiSelectFreeText(in: screen) {
            let options = all.filter { !$0.isMetaOption && $0.number != freeText }
            return (options + [TerminalChoice.advance], nil, prompt)
        }
        return (all.filter { !$0.isMetaOption }, all.first(where: \.isFreeTextEntry), prompt)
    }

    /// The bytes for an option on the screen as it is. While Claude's text row has the cursor, a
    /// digit would only be typed into it: Return sends the typed words when that row is chosen,
    /// ↑ leaves the field before another option's digit (real PTY probe, Claude Code 2.1.296,
    /// 13.10.2026; CaeliCrawler's lead question could not be answered for hours).
    static func keys(for choice: TerminalChoice, on screen: String) -> Data {
        if let grant = ClaudeComputerUsePrompt.dialog(in: screen) {
            return ClaudeComputerUsePrompt.keys(for: choice, on: grant)
        }
        guard choice.number != TerminalChoice.advance.number,
              let field = TerminalChoiceParser.focusedFreeTextRow(in: screen),
              TerminalChoiceParser.multiSelectFreeText(in: screen) == nil else { return keys(for: choice) }
        return choice.number == field ? Data("\r".utf8) : Data([0x1B, 0x5B, 0x41]) + keys(for: choice)
    }

    /// The bytes that choose an option: its digit, or → for "Weiter" on a multi-select page.
    static func keys(for choice: TerminalChoice) -> Data {
        choice.number == TerminalChoice.advance.number ? Data([0x1B, 0x5B, 0x43]) : Data(String(choice.number).utf8)
    }

    /// A dialog with several questions ("←  ☐ Beilagen  ☒ Getränk  ✔ Submit  →"): its question on
    /// screen and the dialog's parts, without the prose and raw tab bar above the options. The same
    /// page reads the same on every tick; another page reads differently.
    static func dialogPrompt(in screen: String) -> String? {
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        // The header sits right above the question, not anywhere on screen (a to-do list has ☐ too).
        guard let first = lines
            .lastIndex(where: { $0.range(of: #"^[❯›>]?\s*1\."#, options: .regularExpression) != nil }),
            let header = lines[max(0, first - 30) ..< first].last(where: TerminalChoiceStep.isStepHeader),
            let question = TerminalChoiceStep.prompt(in: screen)
        else { return nil }
        let parts = header.components(separatedBy: CharacterSet(charactersIn: "☐☒✔←→"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "Submit" }
        guard parts.count > 1 else { return question }
        return question + "\n\n" + String(localized: "Teil eines Dialogs mit \(parts.count) Fragen: ", bundle: .main)
            + parts.joined(separator: " · ")
    }

    /// Claude's dialog frame without its list in view: a dialog taller than the tile, or the cursor
    /// on the unnumbered Next row. Its footer, its tab bar or its "Chat about this" row give it away.
    static func showsDialogFrame(in screen: String) -> Bool {
        let rows = screen.split(separator: "\n").suffix(40).map { $0.trimmingCharacters(in: .whitespaces) }
        return rows.contains { row in
            row.hasPrefix("Enter to select ·") || TerminalChoiceStep.isTabBar(row)
                || row.range(of: #"^[❯›>]?\s*\d+\.\s+Chat about this"#, options: .regularExpression) != nil
        }
    }

    /// What the question says while the list is not in view; only the terminal can answer then.
    static var hiddenListPrompt: String {
        String(
            localized: "Claude fragt im Terminal; die Auswahl passt nicht in die Kachel. Bitte die Session öffnen.",
            bundle: .main,
        )
    }

    /// A reply that names an offered option exactly ("2", "Bier") chooses it instead of typing it.
    static func matchingChoice(_ text: String, in choices: [TerminalChoice]) -> TerminalChoice? {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".)")))
            .lowercased()
        guard !reply.isEmpty else { return nil }
        let offered = choices.filter { $0.number != TerminalChoice.advance.number && !$0.isMetaOption }
        // A number wins over a label: "2" is option 2 even where another option is called "2".
        return offered.first { reply == "\($0.number)" } ?? offered.first { reply == $0.plainLabel.lowercased() }
    }
}
