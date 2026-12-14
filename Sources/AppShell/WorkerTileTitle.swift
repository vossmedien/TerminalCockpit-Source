import Foundation

/// TC#227: the name the Cockpit gives a delegated worker's tile, `<mark> · <project> · #<ticket> <words>`, e.g.
/// `+ · ADPilot · #101 Integration`. The words come from the ticket's title, else the delegation's goal, else its
/// first acceptance criterion; never from the brief's first sentence. Only the words are shortened, at word
/// boundaries, so the ticket stays readable in the sidebar.
enum WorkerTileTitle {
    /// The status the tile's title starts with (`WorkerTileStatus`).
    enum Mark: String, CaseIterable, Sendable {
        /// Open or in work.
        case open = "+"
        /// The bound ticket reached "Abgenommen" (or its predecessor "Erledigt").
        case accepted = "✓"
        /// Stopped, aborted or replaced.
        case discarded = "✗"
    }

    static let maxWords = 4
    static let maxWordCharacters = 34

    /// What one worker tile is named from, gathered on the main actor (`CockpitWorkerTileTitles`).
    struct Input: Equatable, Sendable {
        var mark: Mark
        var ticket: Int?
        /// Issue title, goal, first acceptance criterion: the first with a usable word wins.
        var sources: [String]
    }

    static func title(_ input: Input, project: String) -> String? {
        guard let words = input.sources.lazy.map(words(from:)).first(where: { !$0.isEmpty })
            ?? input.ticket.map({ _ in "" }) else { return nil }
        let ticket = input.ticket.map { "#\($0)" }
        let tail = [ticket, words.isEmpty ? nil : words].compactMap(\.self).joined(separator: " ")
        return [input.mark.rawValue, project, tail].joined(separator: " · ")
    }

    /// A delegation without its own goal carries its brief as goal (`effectiveWorkerGoal`): a goal is one short
    /// line, a brief is not, and the tile's words never come from a brief.
    static func statedGoal(_ goal: String) -> String? {
        let line = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.contains(where: \.isNewline) || line.count > 160 ? nil : line
    }

    /// Whether `title` is one of these names: it may follow a changed mark or ticket title.
    static func isGenerated(_ title: String) -> Bool {
        Mark.allCases.contains { title.hasPrefix($0.rawValue + " · ") }
    }

    /// Two to four content words, without fillers, ticket references or punctuation, cut at a word boundary.
    static func words(from text: String) -> String {
        var kept: [String] = []
        for raw in text.split(whereSeparator: { $0.isWhitespace || $0 == "/" }) {
            let word = raw.trimmingCharacters(in: trimmed)
            guard word.count > 1 || word.first?.isNumber == true, !raw.contains("#"),
                  !fillers.contains(word.lowercased()) else { continue }
            let length = (kept + [word]).joined(separator: " ").count
            if !kept.isEmpty, length > maxWordCharacters {
                break
            }
            kept.append(word.count > maxWordCharacters ? String(word.prefix(maxWordCharacters - 1)) + "…" : word)
            if kept.count == maxWords {
                break
            }
        }
        return kept.joined(separator: " ")
    }

    private static let trimmed = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespaces)
        .subtracting(CharacterSet(charactersIn: "+-"))

    private static let fillers: Set<String> = [
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "eines", "und", "oder",
        "mit", "ohne", "für", "von", "vom", "zu", "zum", "zur", "im", "in", "ins", "am", "an", "auf", "aus", "bei",
        "nach", "vor", "über", "unter", "statt", "als", "wie", "bzw", "ist", "sind", "wird", "werden", "nicht",
        "nur", "auch", "noch", "dann", "dass", "so", "es", "sich", "bitte", "setze", "um", "the", "a", "and",
        "or", "of", "to", "for", "on", "with", "by", "is", "be",
    ]
}
