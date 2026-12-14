import Foundation

/// What Claude's live footer below its input box counts as still running: "1 shell",
/// "2 shells, 1 monitor", "1 Artifact comment monitor". Plugin and Artifact comment monitors never
/// appear in the transcript; the footer is the only place that names them. The turn line above
/// the box ("✻ Worked for 1s · … · 1 monitor still running") is never read: it stays as it was
/// after the turn and does not follow the tasks.
public struct ClaudeFooterWork: Equatable, Sendable {
    public let count: Int
    public let label: String

    public static func parse(_ screen: String) -> Self? {
        let lines = screen.components(separatedBy: "\n")
        // Only below the input box's bottom rule; without a box nothing is read.
        guard let rule = lines.lastIndex(where: isRule), let expression = try? NSRegularExpression(pattern: pattern)
        else { return nil }
        let footer = lines[(rule + 1)...].filter { !$0.contains("still running") }.joined(separator: "\n")
        let range = NSRange(footer.startIndex..., in: footer)
        let matches = expression.matches(in: footer, range: range).compactMap { match -> (Int, String)? in
            guard let whole = Range(match.range, in: footer), let number = Range(match.range(at: 1), in: footer),
                  let count = Int(footer[number])
            else { return nil }
            return (count, String(footer[whole]))
        }
        let count = matches.reduce(0) { $0 + $1.0 }
        return count > 0 ? .init(count: count, label: matches.map(\.1).joined(separator: ", ")) : nil
    }

    private static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= 8 && trimmed.allSatisfy { $0 == "─" || $0 == "━" }
    }

    private static let kinds = [
        "shells?", "monitors?", "local agents?", "background dynamic workflows?", "remote dynamic workflows?",
        "Artifact comment monitors?", "MCP tasks?", "background tasks?", "teams?", "cloud sessions?",
    ]

    private static let pattern = #"\b(\d+) (?:"# + kinds.joined(separator: "|") + #")\b"#
}
