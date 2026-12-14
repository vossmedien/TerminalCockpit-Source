import SwiftUI

/// Renders the Markdown that Codex and the coordinator write (bold, italics, code, links) while
/// keeping line breaks and list markers; falls back to plain text when parsing fails.
struct CockpitMarkdownText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(Self.attributed(text))
    }

    nonisolated static func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible,
        )
        let prepared = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            // Headings are not inline syntax; show them as bold lines instead of raw "#".
            guard let range = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) else { return String(line) }
            return "**" + line[range.upperBound...] + "**"
        }.joined(separator: "\n")
        return (try? AttributedString(markdown: prepared, options: options)) ?? AttributedString(text)
    }
}
