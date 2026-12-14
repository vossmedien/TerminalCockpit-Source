import ClaudeCLIAdapter
import Foundation

/// A question as a card shows it. Sources hand over one text: a status line ("Wartet auf deine
/// Antwort."), then the end of the conversation with the ask in its last paragraphs. The card
/// names the status once, shows the ask first and keeps the rest for "Ganze Frage lesen".
struct CockpitQuestionText: Equatable {
    /// The source's status line, `nil` when the text starts with the question itself.
    let status: String?
    /// The paragraph that asks, without the option lines the card offers as buttons.
    let ask: String
    /// Everything after the status line, for reading the question in full.
    let full: String

    var hasMore: Bool {
        full != ask
    }

    static var statusLines: [String] {
        [
            String(localized: "Wartet auf deine Antwort.", bundle: .main),
            String(localized: "Wartet auf deine Eingabe.", bundle: .main),
            String(localized: "Wartet auf eine Freigabe im Terminal.", bundle: .main),
            String(localized: "Wartet auf eine Auswahl im Terminal:", bundle: .main),
            String(localized: "Fragt dich im Terminal:", bundle: .main),
        ]
    }

    init(status: String?, ask: String, full: String) {
        self.status = status
        self.ask = ask
        self.full = full
    }

    init(_ text: String, dropsOptionLines: Bool = false, statusLines: [String] = Self.statusLines) {
        var paragraphs = text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let head = paragraphs.first, statusLines.contains(head) {
            status = head.trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
            paragraphs.removeFirst()
        } else {
            status = nil
        }
        full = paragraphs.joined(separator: "\n\n")
        // The ask is the last paragraph that asks something, else the last one.
        let index = paragraphs.lastIndex(where: ClaudeDecisionRequest.asks) ?? paragraphs.indices.last
        guard let index else {
            ask = ""
            return
        }
        // A stem and its options come as one paragraph or as a stem followed by a list.
        var start = index
        var end = index
        if start > 0, Self.isOptionList(paragraphs[start]) {
            start -= 1
        }
        while end + 1 < paragraphs.count, Self.isOptionList(paragraphs[end + 1]) {
            end += 1
        }
        let asked = paragraphs[start ... end].joined(separator: "\n")
        ask = dropsOptionLines ? Self.withoutOptionLines(asked) : asked
    }

    static func isOptionList(_ paragraph: String) -> Bool {
        paragraph.split(separator: "\n").allSatisfy(QuestionTextChoices.isOptionLine)
    }

    /// The question without its "1. …" / "(A) …" lines; the whole text when it is nothing else.
    static func withoutOptionLines(_ text: String) -> String {
        let stem = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !QuestionTextChoices.isOptionLine($0) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? text : stem
    }
}
