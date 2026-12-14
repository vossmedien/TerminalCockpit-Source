import CoreDomain
import Foundation

/// Where a captured task came from; only shown in the issue, never used for a decision.
public enum BoardIntakeSource: String, Sendable {
    case cockpit = "Cockpit (Mac)"
    case companion = "Companion (iPhone)"
    case leitstand = "Leitstand (Web)"
}

public enum BoardIntakeRefusal: Error, Equatable, Sendable {
    case emptyText
    case textTooLong
    case repositoryNotAllowed(String)
}

/// The issue the intake would create from a captured text (board plan §5.2 step 1, §6.1).
public struct BoardIntakeDraft: Equatable, Sendable {
    public var repository: String
    public var title: String
    public var body: String
    /// The text as written, after masking. `maskedSecrets` tells that matches were replaced; the
    /// original then stays only where it was typed (plan §4.4).
    public var wording: String
    public var maskedSecrets: Bool
}

/// Pure intake rules: draft, secret masking, duplicate search and the clarification comment. No I/O.
public enum BoardIntake {
    /// Same bound as a companion command's text.
    public static let maximumTextLength = 4000
    static let titleLength = 80

    /// Draft for `text`. `repository` is the explicitly chosen project repository; nil means the intake
    /// repository. Either must be in `allowed` (compared case-insensitively).
    public static func draft(
        text: String, repository: String?, intakeRepository: String, allowed: Set<String>,
        source: BoardIntakeSource,
    ) throws -> BoardIntakeDraft {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BoardIntakeRefusal.emptyText }
        guard trimmed.count <= maximumTextLength else { throw BoardIntakeRefusal.textTooLong }
        let target = repository ?? intakeRepository
        let lowered = Set(allowed.map { $0.lowercased() })
        guard lowered.contains(target.lowercased()) else { throw BoardIntakeRefusal.repositoryNotAllowed(target) }
        let masked = BoardSecretMasking.mask(trimmed)
        let body = ["## Nutzerwortlaut", quote(masked.text), "", "## Herkunft", "Erfasst im \(source.rawValue)."]
            .joined(separator: "\n")
        return BoardIntakeDraft(
            repository: target, title: title(from: masked.text), body: body, wording: masked.text,
            maskedSecrets: masked.count >= 1,
        )
    }

    /// The wording back out of an intake body, without the quote markers; nil when the section is absent.
    public static func wording(in body: String) -> String? {
        var collecting = false
        var found = false
        var lines: [String] = []
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## ") {
                if collecting {
                    break
                }
                collecting = line.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased() == "nutzerwortlaut"
                found = found || collecting
                continue
            }
            guard collecting else { continue }
            if line.hasPrefix("> ") {
                lines.append(String(line.dropFirst(2)))
            } else if line == ">" {
                lines.append("")
            }
        }
        return found ? lines.joined(separator: "\n") : nil
    }

    /// Every line is quoted so a line the user wrote as `## …` can never end the section the cockpit
    /// parses (`BoardBriefing`); the words themselves stay exactly as typed.
    static func quote(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n")
    }

    static func title(from text: String) -> String {
        let first = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? text
        let line = first.trimmingCharacters(in: .whitespaces)
        guard line.count > titleLength else { return line }
        let cut = String(line.prefix(titleLength))
        let words = cut.split(separator: " ")
        let shortened = words.count > 1 ? words.dropLast().joined(separator: " ") : cut
        return shortened + "…"
    }

    // MARK: Duplicates (plan §5.2 step 3)

    /// The existing item that names the same concern, or nil. Deterministic, no model: the words of the
    /// text and of the item title are reduced to stems (lower case, no umlauts, no stop words, six
    /// letters) and compared. A match needs three shared stems (all of them when the shorter side has
    /// fewer, and at least two on each side) and three quarters of the longer side. Ceiling: titles only (the board
    /// holds no bodies
    /// here) and no synonyms, so a differently worded report still opens a new issue. Open items win over
    /// finished ones; only the target and the intake repository are searched.
    public static func duplicate(of text: String, in items: [BoardItem], repositories: [String]) -> BoardItem? {
        let wanted = Set(repositories.map { $0.lowercased() })
        let words = stems(text)
        guard !words.isEmpty else { return nil }
        let scored = items.compactMap { item -> (item: BoardItem, shared: Int)? in
            guard wanted.contains(item.reference.repository.lowercased()) else { return nil }
            let other = stems(item.title)
            let shared = words.intersection(other).count
            let shorter = min(words.count, other.count)
            // Measured on the longer side: a long report that mentions a title's few words in passing
            // is no duplicate of it (review 7.11.2026).
            let longer = max(words.count, other.count)
            guard shorter >= 2, shared >= min(3, shorter), Double(shared) / Double(longer) >= 0.75 else { return nil }
            return (item, shared)
        }
        return scored.min { left, right in
            let leftOpen = !left.item.column.isDone
            let rightOpen = !right.item.column.isDone
            if leftOpen != rightOpen {
                return leftOpen
            }
            if left.shared != right.shared {
                return left.shared > right.shared
            }
            return left.item.reference.number < right.item.reference.number
        }?.item
    }

    static func stems(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "de"))
        let words = folded.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return Set(words.filter { $0.count >= 3 && !stopWords.contains($0) }.map { String($0.prefix(6)) })
    }

    private static let stopWords: Set<String> = [
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "und", "oder",
        "aber", "mit", "ohne", "fur", "von", "vom", "zum", "zur", "auf", "aus", "bei", "nach", "ist", "sind",
        "wird", "werden", "wurde", "hat", "haben", "nicht", "kein", "keine", "auch", "noch", "nur", "wenn",
        "dass", "ich", "mir", "mich", "wir", "sie", "man", "mal", "soll", "sollte", "muss", "kann", "bitte",
        "the", "and", "for", "with", "not", "that", "this", "are", "was", "has", "have",
    ]

    // MARK: Messages

    public static func repeatedReport(wording: String, source: BoardIntakeSource) -> String {
        "Erneut gemeldet (\(source.rawValue)):\n\n\(quote(wording))"
    }

    /// One bundled comment with at most three questions (plan §5.2 step 4); nil without questions.
    public static func clarification(questions: [String]) -> String? {
        let asked = questions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .prefix(3)
        guard !asked.isEmpty else { return nil }
        let lines = asked.enumerated().map { "\($0.offset + 1). \($0.element)" }
        return (["Rückfrage zum Eingang. Bitte kurz antworten, dann geht es weiter:"] + lines).joined(separator: "\n")
    }

    /// Items that appeared in „Eingang“ since `previous` (the wake for the intake agent, AC-12): a
    /// plain comparison of two listings, no model turn.
    public static func newIntakeItems(previous: [BoardItem], current: [BoardItem]) -> [BoardItem] {
        let known = Set(previous.map(\.reference))
        return current.filter { $0.column == .eingang && !known.contains($0.reference) }
    }
}

/// Deterministic secret masking (plan §4.4), a small gitleaks-style rule set for what people paste.
public enum BoardSecretMasking {
    public static let placeholder = "[maskiert]"

    public static func mask(_ text: String) -> (text: String, count: Int) {
        var result = text
        var count = 0
        for rule in rules {
            let range = NSRange(result.startIndex..., in: result)
            let matches = rule.expression.numberOfMatches(in: result, range: range)
            guard matches > 0 else { continue }
            count += matches
            result = rule.expression.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
        return (result, count)
    }

    private struct Rule {
        let expression: NSRegularExpression
        let template: String
    }

    private static let rules: [Rule] = [
        (#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)"#, placeholder),
        (#"github_pat_[A-Za-z0-9_]{20,}"#, placeholder),
        (#"gh[pousr]_[A-Za-z0-9]{20,}"#, placeholder),
        (#"sk-[A-Za-z0-9_-]{20,}"#, placeholder),
        (#"AKIA[0-9A-Z]{16}"#, placeholder),
        (#"xox[abpr]-[A-Za-z0-9-]{10,}"#, placeholder),
        (#"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}"#, placeholder),
        (#"(?i)\b(password|passwort|passwd|token|secret|api[_-]?key)(\s*[:=]\s*)\S+"#, "$1$2\(placeholder)"),
    ].compactMap { pattern, template in
        (try? NSRegularExpression(pattern: pattern)).map { Rule(expression: $0, template: template) }
    }
}
