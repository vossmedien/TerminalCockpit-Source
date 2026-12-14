import Foundation

/// Short, distinct account labels for the menu bar and the minimized sidebar grid. A provider word
/// becomes a prefix, so "Claude Zweitaccount" and "OpenAi Zweit-Account" read "C·Zweit" and
/// "OA·Zweit" instead of the same "Zweit". A label never exceeds `maximumLength` and is shortened
/// with a period, never an ellipsis.
enum UsageShortNames {
    static let maximumLength = 9
    private static let providers = ["claude": "C", "openai": "OA", "codex": "CX"]
    private static let generic: Set = ["account", "konto", "api", "abo"]
    private static let suffixes = ["account", "konto"]

    static func make(_ aliases: [String]) -> [String] {
        var seen: [String: Int] = [:]
        return aliases.map(shortName).map { name in
            seen[name, default: 0] += 1
            let count = seen[name] ?? 1
            return count == 1 ? name : "\(name) \(count)"
        }
    }

    private static func shortName(_ alias: String) -> String {
        // "Jev · OpenRouter", "Claude API · API-Abrechnung": the part after " · " only describes.
        let head = alias.components(separatedBy: " · ").first ?? alias
        var words = head.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" }).map(String.init)
            .filter { $0.contains(where: \.isLetter) }
        let prefix = words.count > 1 ? words.first.flatMap { providers[$0.lowercased()] } : nil
        if prefix != nil {
            words.removeFirst()
        }
        let word = words.first { !generic.contains($0.lowercased()) } ?? words.first ?? alias
        let name = trimmingSuffix(word)
        let budget = maximumLength - (prefix.map { $0.count + 1 } ?? 0)
        let fitted = name.count <= budget ? name : String(name.prefix(budget - 1)) + "."
        return prefix.map { "\($0)·\(fitted)" } ?? fitted
    }

    /// "Zweitaccount" → "Zweit"; the word alone stays as it is.
    private static func trimmingSuffix(_ word: String) -> String {
        for suffix in suffixes where word.count > suffix.count && word.lowercased().hasSuffix(suffix) {
            return String(word.dropLast(suffix.count))
        }
        return word
    }
}
