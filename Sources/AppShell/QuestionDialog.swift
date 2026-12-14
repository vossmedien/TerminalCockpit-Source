import ClaudeCLIAdapter
import Foundation

/// The steps of a question dialog as the CLI declared them (Claude's `AskUserQuestion`): headers,
/// questions, options with their descriptions. The screen stays the truth for which page is open
/// and which keys are pressed; this names the page ("Frage 1/2 · Domain") and explains its options.
struct QuestionDialog: Equatable {
    struct Option: Equatable {
        let label: String
        let detail: String?
    }

    struct Step: Equatable {
        let header: String?
        let question: String
        let options: [Option]
        let multiSelect: Bool
    }

    /// Where the screen stands in the dialog.
    enum Page: Equatable {
        case step(Int)
        /// The review before submitting, after the last step.
        case review
    }

    let steps: [Step]

    init(steps: [Step]) {
        self.steps = steps
    }

    init(_ outline: ClaudeDialogOutline) {
        steps = outline.steps.map { step in
            Step(
                header: step.header, question: step.question,
                options: step.options.map { Option(label: $0.label, detail: $0.description) },
                multiSelect: step.multiSelect,
            )
        }
    }

    /// The page the screen shows, never a guess: the review; the one step asking exactly the
    /// prompt on screen; where the screen cut the question, the one step it starts that also has
    /// all its options on screen; without a prompt, the one step whose options the screen lists.
    /// nil otherwise: "Welches Design?" must not name the page "Welches Design für den Druck?".
    func page(prompt: String?, choices: [TerminalChoice]) -> Page? {
        if prompt == TerminalChoiceStep.reviewPrompt {
            return .review
        }
        let labels = Set(choices.map { Self.comparable($0.plainLabel) })
        let offered = { (index: Int) -> Bool in
            let options = steps[index].options.map { Self.comparable($0.label) }
            return !options.isEmpty && Set(options).isSubset(of: labels)
        }
        let asked = prompt.map(Self.comparable) ?? ""
        guard !asked.isEmpty else {
            return Self.only(steps.indices.filter(offered))
        }
        let exact = steps.indices.filter { Self.comparable(steps[$0].question) == asked }
        if exact.count == 1 {
            return .step(exact[0])
        }
        let cut = exact.isEmpty ? steps.indices.filter {
            let question = Self.comparable(steps[$0].question)
            return !question.isEmpty && (question.hasPrefix(asked) || asked.hasPrefix(question))
        } : exact
        return Self.only(cut.filter(offered))
    }

    private static func only(_ indices: [Int]) -> Page? {
        indices.count == 1 ? .step(indices[0]) : nil
    }

    /// "Frage 1/2 · Domain", or "Antworten prüfen · 2 Fragen" on the review.
    func title(of page: Page) -> String {
        switch page {
        case let .step(index):
            let count = String(localized: "Frage \(index + 1)/\(steps.count)", bundle: .main)
            return steps[index].header.map { count + " · " + $0 } ?? count
        case .review:
            return String(localized: "Antworten prüfen · \(steps.count) Fragen", bundle: .main)
        }
    }

    /// The description the CLI gave the option on screen, on that step.
    func detail(of choice: TerminalChoice, on page: Page) -> String? {
        guard case let .step(index) = page else { return nil }
        let label = Self.comparable(choice.plainLabel)
        return steps[index].options.first { Self.comparable($0.label) == label }?.detail
    }

    /// Letters and digits only: the screen wraps, indents and cuts what the CLI wrote.
    static func comparable(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

extension QuestionDialog {
    /// Every step with its options and their descriptions, for reading the dialog in full.
    var summary: String {
        steps.enumerated().map { index, step in
            let head = step.header.map { "**\(index + 1) · \($0):** " } ?? "**\(index + 1).** "
            let options = step.options.map { option in
                "• " + option.label + (option.detail.map { " – " + $0 } ?? "")
            }
            return ([head + step.question] + options).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// What the page asks: the step's question as the CLI wrote it, uncut by the screen.
    func ask(on page: Page) -> String? {
        guard case let .step(index) = page else { return nil }
        return steps[index].question
    }
}

extension QuestionDialog.Step {
    /// The rows as a receipt names them (TC#147): each at the screen's number, with the label the CLI
    /// declared there where the row is that label or cut from it ("… vollst…", a wrapped first row).
    /// Keys still go by the screen's rows; a tick list keeps its marks, any other row stays as shown.
    func naming(_ choices: [TerminalChoice]) -> [TerminalChoice] {
        guard !multiSelect else { return choices }
        return choices.map { shown in
            let row = QuestionDialog.comparable(shown.label.trimmingCharacters(in: CharacterSet(charactersIn: " …")))
            guard options.indices.contains(shown.number - 1), !row.isEmpty else { return shown }
            let declared = options[shown.number - 1].label
            return QuestionDialog.comparable(declared).hasPrefix(row)
                ? TerminalChoice(number: shown.number, label: declared) : shown
        }
    }
}

extension CockpitQuestion {
    /// A declared dialog of several pages whose page on screen is not read (a small tile showing only the
    /// question's end): how many steps are open is unknown, so it offers no click and takes no answer.
    var dialogPageUnknown: Bool {
        dialogContinues && dialogPage == nil
    }

    /// The dialog page the screen shows, when the CLI declared its steps.
    var dialogPage: QuestionDialog.Page? {
        dialog?.page(prompt: choicePrompt, choices: choices)
    }

    /// The declared step on screen: the page found, else the only step (its rows may be too cut to find it).
    var declaredStep: QuestionDialog.Step? {
        guard let dialog else { return nil }
        switch dialogPage {
        case let .step(index): return dialog.steps[index]
        case .review: return nil
        case nil: return dialog.steps.count == 1 ? dialog.steps[0] : nil
        }
    }

    /// "Frage 1/2 · Domain" while a declared dialog is on screen.
    var dialogTitle: String? {
        guard let dialog, let page = dialogPage else { return nil }
        return dialog.title(of: page)
    }

    /// The description of an option on the page on screen.
    func detail(of choice: TerminalChoice) -> String? {
        guard let dialog, let page = dialogPage else { return nil }
        return dialog.detail(of: choice, on: page)
    }

    /// How cards read the question: a declared dialog asks the step on screen and keeps all its
    /// steps for reading in full; anything else is read from its text.
    var presentedText: CockpitQuestionText {
        guard let dialog else {
            return CockpitQuestionText(completeText, dropsOptionLines: showsOwnOptions)
        }
        guard let page = dialogPage else {
            // The page is not known (cursor on "Next", list out of view): ask what the screen asks,
            // else name no step; the flattened text would ask the last one.
            let steps = dialog.steps.count
            return CockpitQuestionText(
                status: String(localized: "Fragt dich im Terminal", bundle: .main),
                ask: choicePrompt ?? String(localized: "Claude fragt im Terminal (\(steps) Fragen)", bundle: .main),
                full: dialog.summary,
            )
        }
        return CockpitQuestionText(
            status: String(localized: "Fragt dich im Terminal", bundle: .main),
            ask: dialog.ask(on: page) ?? choicePrompt ?? "", full: dialog.summary,
        )
    }

    /// The buttons are the question's own options: the terminal's selection, a Codex question's own
    /// options, or exactly the option lines its ask lists. Suggested, derived, standard and goal-wait
    /// answers, inline or named options stand for none of those lines: they stay on the card (TC#147).
    private var showsOwnOptions: Bool {
        if !choices.isEmpty {
            return true
        }
        switch route {
        case .terminal, .orchestration:
            let listed = QuestionTextChoices.choices(in: completeText)
            let lines = CockpitQuestionText(completeText).ask.split(separator: "\n")
                .filter(QuestionTextChoices.isOptionLine)
            return !listed.isEmpty && textChoices == listed && lines.count == listed.count
                && zip(lines, listed).allSatisfy {
                    QuestionDialog.comparable(String($0)).contains(QuestionDialog.comparable($1.label))
                }
        case .codexAsync:
            return !textChoices.isEmpty
        case .openOnly, .delegation, .goalWait:
            return false
        }
    }
}
