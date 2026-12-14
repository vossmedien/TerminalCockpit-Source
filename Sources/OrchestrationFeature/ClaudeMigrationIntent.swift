import Foundation

/// Recognizes an explicit bulk migration request. AppShell applies the existing steering/YOLO
/// permission and selected Codex account, or opens the session selection when a choice is missing.
public enum ClaudeMigrationIntent {
    public static func isExplicitBatchRequest(_ text: String) -> Bool {
        let value = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "de"))
        // Preservation constraints do not negate the migration. Keep every other denial or
        // condition out of this immediate shortcut; normal chat can resolve its exact scope.
        let intent = preservationConstraints.reduce(value) { text, pattern in
            text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        guard !matches(deferredOrDenied, in: intent) else { return false }
        return matches(#"\bclaude\b"#, in: value)
            && matches(#"\b(?:codex|astra)\b"#, in: value)
            && matches(batchScope, in: value)
            && matches(migrationVerb, in: value)
    }

    private static let preservationConstraints = [
        #"\b(?:kontext|verlauf|historie|wissen|fortschritt|aufgaben|goals?|ziele)"#
            + #"\s+nicht\s+(?:verlieren|verwerfen|loschen)\b"#,
        #"\b(?:goals?|ziele)\s+nicht\s+neu\s+starten\b"#,
        #"\b(?:do\s+not|don't|don’t)\s+(?:lose|discard|delete)\s+(?:the\s+)?(?:context|history|progress)\b"#,
    ]

    private static let deferredOrDenied =
        #"\b(?:nicht|nie|niemals|kein|keine|keinen|keiner|spater|not|never|don't|don’t|later|"#
            + #"wenn|falls|sobald|if|once|unless)\b"#

    private static let batchScope =
        #"\b(?:alle|allen|samtliche|samtlichen|all)\b|"#
            + #"\b(?:offene|offenen|open)\s+(?:claude[\s-]+)?(?:sessions|sitzungen|threads)\b"#

    private static let migrationVerb =
        #"\b(?:umstellen|wechsel\w*|ubernehm\w*|ubernimm\w*|migrier\w*|switch\w*|migrat\w*)\b"#

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
