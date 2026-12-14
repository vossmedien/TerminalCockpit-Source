import ClaudeCLIAdapter
import CompanionAPI
import Foundation

/// An option a question lists in its text ("(A) …", "1) …", "2. …"), answered with its key.
struct TextChoice: Equatable, Hashable {
    let key: String
    let label: String
    var nativeAnswer: String?
    var detail: String?

    /// What goes back to the session: the key, and the option so the answer stands on its own.
    var answer: String {
        nativeAnswer ?? "\(key)) \(label)"
    }

    /// The answer as a choice offered elsewhere (`cockpit_inbox_decisions`) reads it: a bare key ("1")
    /// says nothing as a button there, so it goes with its option (22.11.2026).
    var labeledAnswer: String {
        nativeAnswer == key ? "\(key)) \(label)" : answer
    }
}

/// Finds the options a question offers in its own words, so the card can offer them as buttons
/// where no selection waits in the terminal. Two options in order (A, B … or 1, 2 …) at least.
enum QuestionTextChoices {
    static func choices(in text: String) -> [TextChoice] {
        let lines = lineChoices(in: text)
        if lines.count >= 2 {
            return lines
        }
        let inline = inlineChoices(in: text)
        return inline.isEmpty ? namedChoices(in: text) : inline
    }

    /// Options named after a cue without keys: "Optionen: löschen oder behalten", "Options: keep, drop
    /// or archive". Each word goes back as it was written, so the answer stands on its own.
    private static func namedChoices(in text: String) -> [TextChoice] {
        let cue = #"(?im)\b(?:optionen|options|auswahl|zur wahl)\s*:\s*(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: cue),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range(at: 1), in: text) else { return [] }
        let list = text[range].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".?!")))
        let names = list.replacingOccurrences(of: #"(?i)\s+(?:oder|or)\s+"#, with: ",", options: .regularExpression)
            // Slashes stay: "/tmp/cache löschen" or "CI/CD" are one answer each.
            .split(whereSeparator: { ",;".contains($0) })
            .map { NotificationPlainText.from(String($0)).trimmingCharacters(in: .whitespaces) }
        // Two to six short names; a sentence after the colon is no set of answers.
        guard (2 ... 6).contains(names.count), names.allSatisfy({ !$0.isEmpty && $0.count <= 40 }) else { return [] }
        return names.enumerated().map { index, name in
            TextChoice(key: String(Character(UnicodeScalar(UInt8(65 + index)))), label: name, nativeAnswer: name)
        }
    }

    /// One option per line: "1. …", "1) …", "(1) …", "A) …", "(A) …", "- A: …".
    private static let linePattern = #"^\s*(?:[-•*]\s*)?\(?([1-9]|[A-Fa-f])[\).:]\s+(.+?)\s*$"#

    static func isOptionLine(_ line: Substring) -> Bool {
        line.range(of: linePattern, options: .regularExpression) != nil
    }

    private static func lineChoices(in text: String) -> [TextChoice] {
        guard let regex = try? NSRegularExpression(pattern: linePattern, options: [.anchorsMatchLines])
        else { return [] }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        // Consecutive option lines form a block; the last block after a question or an
        // invitation to choose holds the answers ("1. **Schnell:** …" after "Welche Variante?").
        var blocks: [[NSTextCheckingResult]] = []
        for match in matches {
            if let previous = blocks.last?.last, let gap = Range(
                NSRange(location: previous.range.upperBound, length: match.range.location - previous.range.upperBound),
                in: text,
            ), text[gap].allSatisfy(\.isWhitespace) {
                blocks[blocks.count - 1].append(match)
            } else {
                blocks.append([match])
            }
        }
        guard let block = blocks.last(where: { block in
            guard let start = block.first.flatMap({ Range($0.range, in: text) }) else { return false }
            return asksToChoose(String(text[..<start.lowerBound]))
        }) else { return [] }
        let found = block.compactMap { match -> TextChoice? in
            guard let key = Range(match.range(at: 1), in: text), let label = Range(match.range(at: 2), in: text)
            else { return nil }
            // The number itself is the answer: a lead reading a list in `dontAsk` mode takes "1".
            let value = text[key].uppercased()
            return TextChoice(key: value, label: fullLabel(String(text[label])), nativeAnswer: value)
        }
        return ordered(found)
    }

    /// A list offers answers when the text before it asks: a question, an invitation to choose, or the
    /// reply convention's `❓ Entscheidung:` line — a lead in `dontAsk` mode has no AskUserQuestion, so
    /// its numbered list is the only way to answer (2.11.2026; ADR 0037).
    private static func asksToChoose(_ leadIn: String) -> Bool {
        if ReplyMarker.find(in: leadIn)?.marker == .decision {
            return true
        }
        let lastLine = leadIn.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n").last.map(String.init) ?? ""
        let cue = #"(?i)\b(welche[rsnm]?|wähle|auswahl|option(en)?|variante[n]?|oder|soll ich|möchtest du|willst du|"#
            + #"which|choose|pick|or)\b"#
        return lastLine.hasSuffix("?") || lastLine.range(of: cue, options: .regularExpression) != nil
    }

    /// Options within a sentence: "… (A) du legst sie selbst an … (B) ich baue …".
    private static func inlineChoices(in text: String) -> [TextChoice] {
        guard let regex = try? NSRegularExpression(pattern: #"\(([1-9]|[A-F])\)\s+"#) else { return [] }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var found: [TextChoice] = []
        for (index, match) in matches.enumerated() {
            guard let key = Range(match.range(at: 1), in: text), let start = Range(match.range, in: text)?.upperBound
            else { continue }
            let end = index + 1 < matches.count
                ? Range(matches[index + 1].range, in: text)?.lowerBound ?? text.endIndex : text.endIndex
            let label = String(text[start ..< end])
            let isLast = index + 1 == matches.count
            found.append(TextChoice(key: String(text[key]), label: isLast ? lastInlineLabel(label) : fullLabel(label)))
        }
        return ordered(found)
    }

    /// The first run that starts at 1 or A and counts up without gaps.
    private static func ordered(_ found: [TextChoice]) -> [TextChoice] {
        var run: [TextChoice] = []
        for choice in found {
            if choice.key == "1" || choice.key == "A" {
                if run.count >= 2 {
                    break
                }
                run = [choice]
            } else if let last = run.last, next(after: last.key) == choice.key {
                run.append(choice)
            }
        }
        // A run whose labels say nothing ("1. 1", "2. **") offers no readable buttons: none at all. Values
        // ("1. 2", "2. 4" workers) do say something.
        return run.count >= 2 && run.allSatisfy(isReadable) ? run : []
    }

    /// A label that names its option: a letter or digit, and more than its own key.
    private static func isReadable(_ choice: TextChoice) -> Bool {
        choice.label != choice.key && choice.label.contains { $0.isLetter || $0.isNumber }
    }

    private static func next(after key: String) -> String? {
        guard let scalar = key.unicodeScalars.first,
              let following = Unicode.Scalar(scalar.value + 1) else { return nil }
        return String(Character(following))
    }

    /// The whole option as plain text: a button wraps it, nothing is cut (TC#147: „…“ hid the end of
    /// options a lead wrote out in full).
    static func fullLabel(_ label: String) -> String {
        NotificationPlainText.from(label).split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;.")))
    }

    /// An option inside a sentence runs to the next key; the last one to the end of its sentence, so
    /// the closing request after it ("Sag mir Bescheid.") is no part of it.
    private static func lastInlineLabel(_ label: String) -> String {
        let line = label.split(whereSeparator: \.isNewline).first.map(String.init) ?? label
        guard let end = line.range(of: #"[.!?](?=\s+\p{Lu})"#, options: .regularExpression) else {
            return fullLabel(line)
        }
        return fullLabel(String(line[..<end.lowerBound]))
    }
}

/// The answers a question offers when it lists none of its own: every question the user sees offers
/// buttons, the answer field stays beside them (user, 22.11.2026). Labels are short; the answer that goes
/// back says what the session is to do.
extension QuestionTextChoices {
    /// Ja/Nein where the question asks yes or no, otherwise to go on as recommended, to stop, or to leave
    /// it to the lead.
    static func standardChoices(for text: String) -> [TextChoice] {
        if asksYesOrNo(text) {
            let yes = String(localized: "Ja", bundle: .main), no = String(localized: "Nein", bundle: .main)
            return [.init(key: "1", label: yes, nativeAnswer: yes), .init(key: "2", label: no, nativeAnswer: no)]
        }
        return [
            .init(
                key: "1", label: String(localized: "Wie empfohlen fortfahren", bundle: .main),
                nativeAnswer: String(localized: "Fahre wie von dir empfohlen fort.", bundle: .main),
            ),
            .init(
                key: "2", label: String(localized: "Anhalten", bundle: .main),
                nativeAnswer: String(localized: "Halte hier an und ändere nichts weiter.", bundle: .main),
            ),
            .init(
                key: "3", label: String(localized: "Lead entscheidet", bundle: .main),
                nativeAnswer: String(
                    localized: "Das entscheidet dein Lead: Kläre es mit ihm über cockpit_note.", bundle: .main,
                ),
            ),
        ]
    }

    /// A goal the Cockpit paused: set it again (`resumeAnswer`, which types nothing on top), end it, or hand
    /// the question to the lead. Each goes the goal wait's own answer way.
    static func goalWaitChoices() -> [TextChoice] {
        [
            .init(
                key: "1", label: String(localized: "Weitermachen", bundle: .main),
                nativeAnswer: CockpitClaudeGoalWaits.resumeAnswer,
            ),
            .init(
                key: "2", label: String(localized: "Ziel beenden", bundle: .main),
                nativeAnswer: String(
                    localized: "Beende dein Ziel jetzt selbst mit cockpit_session_goal (clear) und melde das einmal.",
                    bundle: .main,
                ),
            ),
            .init(
                key: "3", label: String(localized: "An den Lead", bundle: .main),
                nativeAnswer: String(
                    localized: "Kläre das mit deinem Lead über cockpit_note und arbeite nach seiner Antwort weiter.",
                    bundle: .main,
                ),
            ),
        ]
    }

    /// The last question of the text asks yes or no when it opens with its verb ("Darf ich …?",
    /// "Soll ich …?"); one that opens with a question word ("Welche …?") or offers "A oder B" does not.
    static func asksYesOrNo(_ text: String) -> Bool {
        let plain = NotificationPlainText.from(text)
        // The last "?" that ends a sentence, not one inside a link ("…?id=1").
        guard let mark = plain.range(of: #"\?(?=\s|$)"#, options: [.regularExpression, .backwards])?.lowerBound
        else { return false }
        // A sentence starts after ". ", "! ", "? ", ": ", "; " or a line break; "v2.1" and "z. B." stay inside.
        let start = plain[..<mark].range(of: #"[.!?:;]\s|\n"#, options: [.regularExpression, .backwards])?
            .upperBound ?? plain.startIndex
        let sentence = plain[start ..< mark].trimmingCharacters(in: .whitespacesAndNewlines)
        let verb = #"^(soll|sollen|sollte|sollten|darf|darfst|dürfen|kann|kannst|können|könnte|könntest|ist|sind|"#
            + #"hast|hat|habe|willst|möchtest|wollen|würdest|würde|magst|bist|passt|stimmt|gibst|"#
            + #"shall|should|can|could|may|do|does|is|are|will|would)\b"#
        return sentence.range(of: verb, options: [.regularExpression, .caseInsensitive]) != nil
            && sentence.range(of: #"\s(oder|or)\s"#, options: [.regularExpression, .caseInsensitive]) == nil
    }
}
