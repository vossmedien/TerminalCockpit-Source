import Foundation

/// The user's answers to a whole declared dialog, collected on one card before any key goes out:
/// every open question at once instead of one page per terminal step (13.10.2026).
struct QuestionDialogAnswers: Equatable {
    struct Answer: Equatable {
        /// Chosen option labels, in the dialog's order.
        var options: [String] = []
        /// A typed answer; only single-choice steps take one (their "Type something" row).
        var text = ""

        var isGiven: Bool {
            !options.isEmpty || !typed.isEmpty
        }

        /// The typed words as one line: the dialog's text row takes no line breaks.
        var typed: String {
            text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        }
    }

    /// The first step the card asks; earlier ones were answered in the terminal already.
    let start: Int
    private(set) var answers: [Int: Answer] = [:]

    func answer(_ step: Int) -> Answer {
        answers[step] ?? Answer()
    }

    /// Picks an option: a single-choice step replaces its answer, a multi-select step toggles it.
    mutating func choose(_ label: String, step: Int, in dialog: QuestionDialog) {
        guard dialog.steps.indices.contains(step) else { return }
        var answer = answer(step)
        if dialog.steps[step].multiSelect {
            if answer.options.contains(label) {
                answer.options.removeAll { $0 == label }
            } else {
                let order = dialog.steps[step].options.map(\.label)
                answer.options = order.filter { $0 == label || answer.options.contains($0) }
            }
        } else {
            answer.options = answer.options == [label] ? [] : [label]
            answer.text = ""
        }
        answers[step] = answer
    }

    /// Typing replaces a single-choice step's option: the dialog takes one or the other.
    mutating func type(_ text: String, step: Int) {
        var answer = answer(step)
        answer.text = text
        if !answer.typed.isEmpty {
            answer.options = []
        }
        answers[step] = answer
    }

    /// The steps from `start` on that still lack an answer.
    func missing(in dialog: QuestionDialog) -> [Int] {
        Array(dialog.steps.indices.dropFirst(start)).filter { !answer($0).isGiven }
    }

    /// Why the card cannot send yet ("Noch offen: Frage 2 · Beilagen"), nil once every step has one.
    func blocker(in dialog: QuestionDialog) -> String? {
        let open = missing(in: dialog)
        guard !open.isEmpty else { return nil }
        return String(localized: "Noch offen: ", bundle: .main)
            + open.map { stepName($0, in: dialog) }.joined(separator: ", ")
    }

    /// Count and names of unanswered steps for a kept partial hook pick
    /// ("Noch 1 Frage offen: Frage 2 · Zahl") (TC#288).
    func openSummary(in dialog: QuestionDialog) -> String? {
        let open = missing(in: dialog)
        guard !open.isEmpty else { return nil }
        let names = open.map { stepName($0, in: dialog) }.joined(separator: ", ")
        let prefix = open.count == 1
            ? String(localized: "Noch 1 Frage offen: ", bundle: .main)
            : String(localized: "Noch \(open.count) Fragen offen: ", bundle: .main)
        return prefix + names
    }

    private func stepName(_ index: Int, in dialog: QuestionDialog) -> String {
        let number = String(localized: "Frage \(index + 1)", bundle: .main)
        return dialog.steps[index].header.map { number + " · " + $0 } ?? number
    }

    /// What was answered, one line per step, for the journal and Jev.
    func summary(in dialog: QuestionDialog) -> String {
        dialog.steps.indices.dropFirst(start).map { index in
            let answer = answer(index)
            let given = answer.typed.isEmpty ? answer.options.joined(separator: ", ") : answer.typed
            return dialog.steps[index].question + " → " + given
        }.joined(separator: "\n")
    }
}

extension CockpitQuestion {
    /// Where a card asks the whole declared dialog at once: from the step on screen, when the dialog
    /// has several steps or a multi-select one (a single choice is one press already). While Claude's hook
    /// waits on the call, from the first step whatever the screen shows: the hook answers the whole call and
    /// knows nothing of a page picked with keys (TC#288).
    var wholeDialogStart: Int? {
        guard dialogContinues, let dialog else { return nil }
        let start: Int
        if ClaudeQuestionHooks.holds(sessionID, questions: dialog.steps.map(\.question)) {
            start = 0
        } else if case let .step(index)? = dialogPage {
            start = index
        } else {
            return nil
        }
        guard dialog.steps.dropFirst(start).allSatisfy({ !$0.options.isEmpty }) else { return nil }
        return start
    }

    /// A page of a declared dialog with more to come (another step, the review): answering it does not
    /// close the question, the dialog's closing does. Resolved early, the next pages and the review with
    /// its submit stayed hidden for half an hour as "answered" (13.10.2026).
    var dialogContinues: Bool {
        guard route == .openOnly, let dialog else { return false }
        return dialog.steps.count > 1 || dialog.steps.first?.multiSelect == true
    }
}
