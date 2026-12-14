import Foundation

/// A question dialog with several parts walks through them on screen ("← □ Merchant □ Booking
/// ✔ Submit →") and ends on a review before submitting; the card follows the part on screen.
enum TerminalChoiceStep {
    /// What the review page before submitting reads as its prompt.
    static let reviewPrompt = String(localized: "Antworten prüfen und absenden", bundle: .main)

    /// The part the selection on screen asks: the lines right above its first option.
    static func prompt(in screen: String) -> String? {
        if let grant = ClaudeComputerUsePrompt.dialog(in: screen) {
            return grant.prompt
        }
        // Wrapped questions are drawn with a "│ " gutter; it is no part of the words.
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "│")))
        }
        if lines.contains(where: { $0.localizedCaseInsensitiveContains("Review your answers") }) {
            return reviewPrompt
        }
        if let goal = codexGoalResumePrompt(in: screen) {
            return goal
        }
        guard let first = lines
            .lastIndex(where: { $0.range(of: #"^[❯›>]?\s*1\."#, options: .regularExpression) != nil })
        else { return nil }
        var prompt: [String] = []
        for line in lines[..<first].reversed() {
            if line.isEmpty {
                if prompt.isEmpty {
                    continue
                }
                break
            }
            if isStepHeader(line) || prompt.count == 12 {
                break
            }
            prompt.insert(line, at: 0)
        }
        return prompt.isEmpty ? nil : prompt.joined(separator: " ")
    }

    /// Codex's "Resume paused goal?" picker, known by its two native option rows with their
    /// descriptions: its goal text wraps over many rows, and while a turn streams behind the open
    /// picker those rows mix words of several frames (CaeliCrawler, 13.10.2026: "koordinierten
    /// der", "• Wo"). The card names the picker, so one picker stays one card and a press is not
    /// refused because its prompt changed. Another dialog that merely offers these labels is none.
    static func codexGoalResumePrompt(in screen: String) -> String? {
        let labels = TerminalChoiceParser.choices(in: screen).map(\.plainLabel)
        let rows = screen.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard labels == ["Resume goal", "Leave paused"],
              rows.contains(where: { $0.hasSuffix("1. Resume goal Mark it active and continue when idle") }),
              rows.contains(where: { $0.hasPrefix("2. Leave paused Keep it paused; use /goal") })
        else { return nil }
        return String(
            localized: "Codex fragt im Terminal, ob das pausierte native Goal fortgesetzt werden soll.",
            bundle: .main,
        )
    }

    /// The tab bar of a dialog with several questions, or the chip of a single one (" ☐ Getränk").
    /// A chip alone reads like a to-do line, so it counts only right above a question.
    static func isStepHeader(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return isTabBar(line) || trimmed.hasPrefix("☐ ") || trimmed.hasPrefix("☒ ")
    }

    static func isTabBar(_ line: String) -> Bool {
        line.contains("Submit") && (line.contains("←") || line.contains("→"))
    }

    /// The screen prompt for reading, checked against the question's own text. A redraw that does not
    /// clear a row leaves the tail of an earlier message behind its new words, so the joined rows
    /// interleave two texts (vsmBooking, 17.10.2026: "kommt aber  . Ihren einen Hinweis … nicht an").
    /// Only words that continue the question's text in order are kept; without such evidence the
    /// prompt stays as shown. Page keys keep using the raw prompt, which matches the screen.
    static func readablePrompt(_ prompt: String?, question: String) -> String? {
        guard let prompt else { return nil }
        // Whole words only: " kommt aber " must not match inside another word.
        let reference = " " + words(question).joined(separator: " ") + " "
        let shown = words(prompt)
        func continues(_ candidate: [String]) -> Bool {
            reference.contains(" " + candidate.joined(separator: " ") + " ")
        }
        guard reference.count > 2, !continues(shown) else { return prompt }
        var kept: [String] = []
        for word in shown where continues(kept + [word]) {
            kept.append(word)
        }
        // Too little left (e.g. a word the terminal split while wrapping) proves nothing; show as is.
        return kept.count * 2 < shown.count ? prompt : kept.joined(separator: " ")
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}
