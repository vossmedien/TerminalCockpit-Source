import Foundation

/// How the iPhone reads a question: what it asks first, the conversation before it on demand.
/// The Mac sends one text (a status line, then the end of the turn), often long and in Markdown.
public extension CompanionQuestion {
    /// Trimmed short inbox number (`Q<n>`) when present; nil for empty or older payloads.
    var displayShortID: String? {
        guard let trimmed = shortID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// The step of a dialog, else the last paragraph that asks, else the last paragraph.
    var ask: String {
        if let prompt = choicePrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            return prompt
        }
        let paragraphs = Self.paragraphs(of: text)
        return paragraphs.last(where: { $0.contains("?") }) ?? paragraphs.last ?? text
    }

    /// Everything but the ask and the status line, when there is more to read.
    var context: String? {
        let rest = Self.paragraphs(of: text).filter { $0 != ask }.joined(separator: "\n\n")
        return rest.isEmpty ? nil : rest
    }

    /// The ask says something on its own. A screen read cut mid-line ("• Wo") or an empty prompt
    /// does not: the iPhone then names the open question and points to its terminal instead.
    /// A short complete question ("OK?") stays answerable; only a cut list line or a word scrap without
    /// a question mark counts as a fragment. A deliberately simple heuristic; the Mac parser stays the remedy.
    var hasReadableAsk: Bool {
        let trimmed = ask.trimmingCharacters(in: .whitespacesAndNewlines)
        let letters = trimmed.unicodeScalars.count(where: CharacterSet.letters.contains)
        if trimmed.contains("?") {
            return letters > 0
        }
        let listLine = trimmed.first.map { "•-*–".contains($0) } ?? false
        return listLine ? letters >= 8 : letters >= 3
    }

    /// The session asks the user to end its goal with `/goal clear` itself. The phone has no command
    /// for that, so it says plainly where to do it instead of offering to resume the goal.
    var asksToClearGoal: Bool {
        text.localizedCaseInsensitiveContains("/goal clear")
    }

    /// Paragraphs without the Mac's status line ("Wartet auf deine Antwort.").
    internal static func paragraphs(of text: String) -> [String] {
        let paragraphs = text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = paragraphs.first, paragraphs.count > 1, statusLines.contains(first) else {
            return paragraphs
        }
        return Array(paragraphs.dropFirst())
    }

    private static let statusLines: Set<String> = [
        "Wartet auf deine Antwort.", "Wartet auf deine Eingabe.", "Wartet auf eine Freigabe im Terminal.",
        "Wartet auf eine Auswahl im Terminal:", "Fragt dich im Terminal:",
    ]
}

/// The phone's project and session search: every word of the query appears in one of the fields,
/// ignoring case and diacritics. An empty query keeps everything.
public enum CompanionSearch {
    public static func matches(_ query: String, in fields: [String]) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return terms.allSatisfy { term in fields.contains { $0.localizedStandardContains(term) } }
    }
}
