import Foundation

/// One written answer to a whole dialog (Claude's `AskUserQuestion` with several questions): a line per
/// open question, as the Inbox, a banner's reply or the iPhone sends it. It goes out like the card's
/// form, every step and the submit at once, instead of one answer per page plus "Submit answers"
/// (TC#147, 22.11.2026). Nil unless every open step finds its answer; one open step is the page the card
/// or the terminal answers as before.
extension QuestionDialogAnswers {
    init?(text: String, dialog: QuestionDialog, start: Int) {
        let open = Array(dialog.steps.indices.dropFirst(start))
        var parts = text.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if parts.count == 1 {
            parts = Self.inlineNumbered(parts[0], count: open.count)
                ?? parts[0].split(separator: ";").map(String.init)
        }
        guard open.count > 1, parts.count == open.count else { return nil }
        self.init(start: start)
        for (step, part) in zip(open, parts) {
            // A numbered part answers the question of its number, not the one at its position.
            guard Self.number(of: part).map({ $0 == step - start + 1 || $0 == step + 1 }) ?? true else { return nil }
            let value = Self.answerPart(part, step: dialog.steps[step])
            // Words of their own only where the part names its question ("2: …", "Getränk: …"): a sentence
            // that merely has as many parts ("Variante A; aber ohne Migration") answers nothing.
            let keyed = value != part.trimmingCharacters(in: .whitespaces)
            guard take(value, step: step, in: dialog, typing: keyed) else { return nil }
        }
        guard missing(in: dialog).isEmpty else { return nil }
    }

    /// "1) Bier 2) Brezel, Salat" in one line: a part per number, which must run 1, 2, … for exactly the
    /// open questions (Q819). Each part keeps its number, so it is read like a numbered line.
    private static func inlineNumbered(_ line: String, count: Int) -> [String]? {
        guard count > 1,
              let regex = try? NSRegularExpression(pattern: #"(?:^|(?<=\s))(\d+)\s*[.:)]\s+"#) else { return nil }
        let text = line.trimmingCharacters(in: .whitespaces)
        let range = NSRange(text.startIndex..., in: text)
        let marks = regex.matches(in: text, range: range)
        guard marks.count == count, marks[0].range.location == 0 else { return nil }
        let numbers = marks.compactMap { Range($0.range(at: 1), in: text).flatMap { Int(text[$0]) } }
        guard numbers == Array(1 ... count) else { return nil }
        return marks.indices.compactMap { index in
            let start = marks[index].range.location
            let end = index + 1 < marks.count ? marks[index + 1].range.location : range.length
            return Range(NSRange(location: start, length: end - start), in: text)
                .map {
                    text[$0].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ";,")))
                }
        }
    }

    private static func number(of part: String) -> Int? {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        guard let key = trimmed.range(of: #"^(?i:frage|question)?\s*\d+\s*[.:)]\s+"#, options: .regularExpression)
        else { return nil }
        return Int(trimmed[key].filter(\.isNumber))
    }

    /// The words after "Frage → ", "1: ", "2) " or the step's header or question with a colon.
    static func answerPart(_ part: String, step: QuestionDialog.Step) -> String {
        var value = part.trimmingCharacters(in: .whitespaces)
        if let arrow = value.range(of: "→", options: .backwards) ?? value.range(of: "->", options: .backwards) {
            value = String(value[arrow.upperBound...])
        } else if let key = value.range(of: #"^(?i:frage|question)?\s*\d+\s*[.:)]\s+"#, options: .regularExpression) {
            value = String(value[key.upperBound...])
        } else {
            for name in [step.header, step.question].compactMap(\.self) where !name.isEmpty {
                let prefix = name + ":"
                if value.lowercased().hasPrefix(prefix.lowercased()) {
                    value = String(value.dropFirst(prefix.count))
                    break
                }
            }
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    /// An option by its number or label; several, comma-separated, on a multi-select step; otherwise the
    /// words as typed, which only a single-choice step takes and only where the part named its question.
    private mutating func take(_ value: String, step: Int, in dialog: QuestionDialog, typing: Bool) -> Bool {
        let options = dialog.steps[step].options
        let match = { (word: String) -> String? in
            let word = word.trimmingCharacters(in: .whitespaces)
            if let number = Int(word), options.indices.contains(number - 1) {
                return options[number - 1].label
            }
            return options.first { $0.label.compare(word, options: [.caseInsensitive, .diacriticInsensitive])
                == .orderedSame
            }?.label
        }
        guard !value.isEmpty else { return false }
        if dialog.steps[step].multiSelect {
            let labels = value.split(separator: ",").map { match(String($0)) }
            guard !labels.isEmpty, labels.allSatisfy({ $0 != nil }) else { return false }
            for label in labels.compactMap(\.self) where !answer(step).options.contains(label) {
                choose(label, step: step, in: dialog)
            }
        } else if let label = match(value) {
            choose(label, step: step, in: dialog)
        } else if typing {
            type(value, step: step)
        } else {
            return false
        }
        return true
    }
}

extension CockpitRootView {
    /// The written answer to a whole dialog, where it answers every open step; nil sends it as before.
    func wholeDialogAnswers(_ question: CockpitQuestion, text: String) -> QuestionDialogAnswers? {
        guard let start = question.wholeDialogStart, let dialog = question.dialog else { return nil }
        return QuestionDialogAnswers(text: text, dialog: dialog, start: start)
    }

    /// Sends the whole dialog like the card's form. An earlier answer under way keeps this one out. A walk
    /// that stopped may have pressed some steps already: the card gets the words back to check, the Inbox
    /// gives up instead of typing them again into what the dialog shows now.
    func submitWholeDialog(
        _ question: CockpitQuestion, answers: QuestionDialogAnswers, text: String, actionID: UUID,
    ) async -> Bool {
        guard !CockpitQuestionInFlight.ids.contains(question.id) else {
            CockpitQuestionDelivery.note(actionID, CockpitQuestionDelivery.inFlightText, .handled)
            return false
        }
        guard await submitDialog(question, answers: answers) else {
            questionCenter.endDelivery(question, unsentText: text)
            CockpitQuestionDelivery.note(actionID, Self.dialogNotSubmittedText)
            return false
        }
        return true
    }

    static let dialogNotSubmittedText = String(
        localized: "Der Dialog wurde nicht vollständig abgeschickt; bitte in der Session nachsehen.",
        bundle: .main,
    )
}

/// TC#267: the picks for a dialog of several questions its hook holds, one per question as the inbox offers them
/// (`CockpitQuestion.questionOptions`), until every question has one and they go out as one hook answer. Keyed
/// by the hook request: a later call with the same questions starts without them.
@MainActor
enum CockpitQuestionHookPicks {
    static var picks: [String: QuestionDialogAnswers] = [:]
}

enum CollectedHookAnswer: Equatable {
    case complete(QuestionDialogAnswers)
    /// Kept; another question still lacks its pick. The words name the count and open questions (TC#288).
    case partial(String)
}

extension CockpitRootView {
    /// A whole written answer, or one pick added to those kept for this hook request; nil when the words name no
    /// option. Every question from the first counts: the hook answers the whole call.
    func collectHookAnswer(
        _ question: CockpitQuestion, text: String, dialog: QuestionDialog, request: String,
    ) -> CollectedHookAnswer? {
        let waiting = Set(ClaudePermissionApprovals.shared.pending.values.map(\.requestID))
        CockpitQuestionHookPicks.picks = CockpitQuestionHookPicks.picks.filter { waiting.contains($0.key) }
        if let whole = QuestionDialogAnswers(text: text, dialog: dialog, start: 0) {
            CockpitQuestionHookPicks.picks[request] = nil
            return .complete(whole)
        }
        guard let pick = question.hookPick(text) else {
            return QuestionDialogAnswers(singleHookAnswer: text, dialog: dialog).map { .complete($0) }
        }
        var answers = CockpitQuestionHookPicks.picks[request] ?? QuestionDialogAnswers(start: 0)
        if answers.answer(pick.step).options != [pick.label] {
            answers.choose(pick.label, step: pick.step, in: dialog)
        }
        guard answers.missing(in: dialog).isEmpty else {
            CockpitQuestionHookPicks.picks[request] = answers
            return .partial(answers.openSummary(in: dialog) ?? "")
        }
        CockpitQuestionHookPicks.picks[request] = nil
        return .complete(answers)
    }
}

extension QuestionDialogAnswers {
    /// One question's answer beyond a single option (`hookPick`): a multi-select question's labels or numbers,
    /// comma-separated, else the words for a single-choice question's own text row. Nil for a bare number.
    init?(singleHookAnswer text: String, dialog: QuestionDialog) {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard dialog.steps.count == 1, let step = dialog.steps.first, !reply.isEmpty, Int(reply) == nil else {
            return nil
        }
        self.init(start: 0)
        guard step.multiSelect else {
            type(reply, step: 0)
            return
        }
        let labels = reply.split(separator: ",").map { part -> String? in
            let word = part.trimmingCharacters(in: .whitespaces)
            if let number = Int(word) {
                return step.options.indices.contains(number - 1) ? step.options[number - 1].label : nil
            }
            return step.options.first { CockpitQuestion.answerKey($0.label) == CockpitQuestion.answerKey(word) }?
                .label
        }
        guard !labels.isEmpty, labels.allSatisfy({ $0 != nil }) else { return nil }
        for label in Set(labels.compactMap(\.self)) {
            choose(label, step: 0, in: dialog)
        }
    }
}

extension CockpitQuestion {
    /// TC#267: each question's options of a dialog of several questions its PermissionRequest hook waits on,
    /// named by the question's header ("Farbe: Rot") or number ("Frage 2: Zwei"). A click picks for its
    /// question; once each has one they go out as one hook answer (`CockpitQuestionHookPicks`). None without a
    /// waiting hook, with a multi-select question, or where two would read alike.
    var questionOptions: [(text: String, step: Int, label: String)] {
        guard route == .openOnly, let dialog, dialog.steps.count > 1,
              dialog.steps.allSatisfy({ !$0.multiSelect && !$0.options.isEmpty }),
              ClaudeQuestionHooks.holds(sessionID, questions: dialog.steps.map(\.question)) else { return [] }
        let headers = dialog.steps.map { ($0.header ?? "").trimmingCharacters(in: .whitespaces) }
        let named = !headers.contains("") && Set(headers.map(QuestionDialog.comparable)).count == headers.count
        let options = dialog.steps.indices.flatMap { step -> [(text: String, step: Int, label: String)] in
            let name = named ? headers[step] : String(localized: "Frage \(step + 1)", bundle: .main)
            return dialog.steps[step].options.map { (text: name + ": " + $0.label, step: step, label: $0.label) }
        }
        return Set(options.map { Self.answerKey($0.text) }).count == options.count ? options : []
    }

    /// How `hookPick` compares an answer with an option: case and accents aside.
    static func answerKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// The question and option an answer names: one of `questionOptions` ("Farbe: Rot"), else an option of a
    /// single question by its number or label, or a label only one question of the dialog offers. A number
    /// on a dialog of several questions names none: its screen page does not move without keys.
    func hookPick(_ text: String) -> (step: Int, label: String)? {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let same = { (label: String) in Self.answerKey(label) == Self.answerKey(reply) }
        if let named = questionOptions.first(where: { same($0.text) }) {
            return (named.step, named.label)
        }
        guard let dialog, !reply.isEmpty else { return nil }
        let single = dialog.steps.indices.filter { !dialog.steps[$0].multiSelect }
        if dialog.steps.count == 1, let step = single.first, let number = Int(reply) {
            let options = dialog.steps[step].options
            return options.indices.contains(number - 1) ? (step, options[number - 1].label) : nil
        }
        let hits = single.flatMap { step in
            dialog.steps[step].options.filter { same($0.label) }.map { (step: step, label: $0.label) }
        }
        return hits.count == 1 ? hits[0] : nil
    }
}
