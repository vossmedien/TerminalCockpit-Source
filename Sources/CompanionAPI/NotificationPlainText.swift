import Foundation

/// System notifications show plain text: Markdown markers such as ** or ` would appear literally.
public enum NotificationPlainText {
    public static func from(_ markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible,
        )
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let range = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) else { return String(line) }
            return String(line[range.upperBound...])
        }
        let prepared = lines.joined(separator: "\n")
        guard let attributed = try? AttributedString(markdown: prepared, options: options) else { return markdown }
        return String(attributed.characters)
    }
}
