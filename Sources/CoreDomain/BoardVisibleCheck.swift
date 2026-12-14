import Foundation

/// TC#330: judges whether an evidence line reports an executed, passing visible/E2E check rather than
/// only carrying the prefix while stating that E2E is still open, pending, skipped or failed.
public enum BoardVisibleCheck {
    private static let prefixes = ["sichtbeleg:", "sichtprüfung:", "e2e:"]

    /// Word-bounded zero counts and negated failure phrases that appear in passing E2E lines.
    /// Word boundaries prevent stripping "0 fail" inside "10 fail" or "20 offen".
    private static let benignNegationPattern =
        #"(?<![\p{L}\p{N}])(?:0\s+(?:offen|open|fail(?:ed)?|fehlgeschlagen|durchgefallen|blockiert|blocked"#
            + #"|ausstehend|pending|skipped|übersprungen)"#
            + #"|keine?\s+fehler|ohne\s+fehler|nicht\s+fehlgeschlagen"#
            + #"|keine\s+offenen|kein\s+offene[rs]?)(?![\p{L}\p{N}])"#

    /// Word-bounded markers stating that the visible/E2E check did not run, is still open, or failed.
    private static let nonExecutedPattern =
        #"(?<![\p{L}\p{N}])(?:ausstehend|steht\s+aus|stehen\s+aus"#
            + #"|nicht\s+(?:ausgeführt|durchgeführt|getestet|geprüft|gelaufen|gestartet|möglich)"#
            + #"|noch\s+offen|ist\s+offen|bleibt\s+offen|bleiben\s+offen|offen\s+am|offen$"#
            + #"|e2e\s+offen|sichtbeleg\s+offen|sichtprüfung\s+offen"#
            + #"|kein(?:e)?\s+(?:e2e|sichtbeleg|sichtprüfung|journey|prüfung|test)"#
            + #"|übersprungen|durchgefallen|fehlgeschlagen|blockiert|ungetestet|fehlt|folgt|geplant|entfällt|rot"#
            + #"|pending|skipped|failed|fail|blocked|not\s+run|not\s+executed|not\s+tested"#
            + #"|to\s+be\s+done|tbd|todo|n/a)(?![\p{L}\p{N}])"#

    private static let benignRegex = try? NSRegularExpression(pattern: benignNegationPattern)
    private static let rejectRegex = try? NSRegularExpression(pattern: nonExecutedPattern)

    /// Standalone leading words of the body or of a `|`-separated segment that mark an open/failed check.
    private static let leadingRejectWords: Set<String> = ["offen", "fail", "nein", "no"]

    public static func isExecuted(_ line: String) -> Bool {
        isExecuted(line, prefixes: prefixes)
    }

    /// The same judgement for lines with other prefixes (lowercased), e.g. a live check (`LiveEndState`).
    public static func isExecuted(_ line: String, prefixes: [String]) -> Bool {
        let lower = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }) else { return false }
        let body = lower.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !["-", "–", "—"].contains(body) else { return false }
        let scrubbed = replaceMatches(benignRegex, in: body, with: " ")
        if hasMatch(rejectRegex, in: scrubbed) {
            return false
        }
        let segments = scrubbed.split(separator: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for segment in segments {
            let firstWord = segment.split { !$0.isLetter && !$0.isNumber }.first.map(String.init) ?? ""
            if leadingRejectWords.contains(firstWord) {
                return false
            }
        }
        return true
    }

    private static func replaceMatches(
        _ regex: NSRegularExpression?,
        in text: String,
        with template: String,
    ) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func hasMatch(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }
}
