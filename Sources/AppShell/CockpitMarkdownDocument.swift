import CockpitInboxFeature
import Foundation

/// Block structure of the Markdown the coordinator and sessions write: headings, lists, tables,
/// code, quotes and rows of action buttons. Inline syntax stays for `CockpitMarkdownText`.
struct CockpitMarkdownDocument: Equatable {
    enum Block: Equatable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case list(ordered: Bool, items: [String])
        case code(language: String?, text: String)
        case quote(String)
        case table(header: [String], rows: [[String]])
        case rule
        /// A line made only of `cockpit://` links, shown as buttons.
        case actions([CockpitMarkdownAction])
    }

    let blocks: [Block]

    init(_ text: String) {
        var parser = Parser(lines: text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))
        blocks = parser.parse()
    }

    /// The plain text a copy should carry: the original Markdown, trimmed.
    static func copyText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A button the coordinator offers in its answer: `[Ja](cockpit://antwort?text=Ja)` answers in the
/// chat, `[FillIt öffnen](cockpit://oeffnen?session=FillIt)` opens a session.
struct CockpitMarkdownAction: Equatable {
    enum Kind: Equatable {
        case reply(String)
        case openSession(String)
    }

    let title: String
    let kind: Kind

    init?(title: String, url: URL) {
        guard url.scheme == "cockpit",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        let value = { (name: String) in items.first { $0.name == name }?.value?.nonEmptyTrimmed }
        switch url.host() {
        case "antwort":
            guard let text = value("text") ?? title.nonEmptyTrimmed else { return nil }
            kind = .reply(text)
        case "oeffnen":
            guard let session = value("session") else { return nil }
            kind = .openSession(session)
        default:
            return nil
        }
        self.title = title.removingPercentEncoding ?? title
    }
}

private struct Parser {
    let lines: [String]
    var index = 0
    var blocks: [CockpitMarkdownDocument.Block] = []
    var paragraph: [String] = []

    mutating func parse() -> [CockpitMarkdownDocument.Block] {
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
            } else if trimmed.hasPrefix("```") {
                flushParagraph()
                parseCode(language: String(trimmed.dropFirst(3)).nonEmptyTrimmed)
            } else if let heading = Self.heading(trimmed) {
                flushParagraph()
                blocks.append(heading)
                index += 1
            } else if Self.isRule(trimmed) {
                flushParagraph()
                blocks.append(.rule)
                index += 1
            } else if trimmed.hasPrefix(">") {
                flushParagraph()
                parseQuote()
            } else if Self.listItem(trimmed) != nil {
                flushParagraph()
                parseList()
            } else if trimmed.contains("|"), index + 1 < lines.count, Self.isTableSeparator(lines[index + 1]) {
                flushParagraph()
                parseTable()
            } else {
                paragraph.append(line)
                index += 1
            }
        }
        flushParagraph()
        return blocks
    }

    private mutating func flushParagraph() {
        guard !paragraph.isEmpty else { return }
        let text = paragraph.joined(separator: "\n")
        paragraph = []
        if let actions = Self.actions(text) {
            blocks.append(.actions(actions))
        } else {
            blocks.append(.paragraph(text))
        }
    }

    private mutating func parseCode(language: String?) {
        index += 1
        var body: [String] = []
        while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            body.append(lines[index])
            index += 1
        }
        index += 1
        blocks.append(.code(language: language, text: body.joined(separator: "\n")))
    }

    private mutating func parseQuote() {
        var body: [String] = []
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(">") else { break }
            body.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
            index += 1
        }
        blocks.append(.quote(body.joined(separator: "\n")))
    }

    private mutating func parseList() {
        var items: [String] = []
        var ordered = false
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let item = Self.listItem(trimmed) {
                let depth = line.prefix { $0 == " " }.count / 2
                if items.isEmpty {
                    ordered = item.ordered
                } else if depth == 0, item.ordered != ordered {
                    break
                }
                items.append(String(repeating: "  ", count: min(depth, 3)) + item.text)
            } else if !trimmed.isEmpty, line.hasPrefix("  "), !items.isEmpty {
                items[items.count - 1] += " " + trimmed
            } else {
                break
            }
            index += 1
        }
        blocks.append(.list(ordered: ordered, items: items))
    }

    private mutating func parseTable() {
        let header = Self.cells(lines[index])
        index += 2
        var rows: [[String]] = []
        while index < lines.count, lines[index].contains("|"),
              !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
            let cells = Self.cells(lines[index])
            rows.append((0 ..< header.count).map { $0 < cells.count ? cells[$0] : "" })
            index += 1
        }
        blocks.append(.table(header: header, rows: rows))
    }
}

private extension Parser {
    static func heading(_ line: String) -> CockpitMarkdownDocument.Block? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1 ... 6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return .heading(level: hashes, text: line.dropFirst(hashes).trimmingCharacters(in: .whitespaces))
    }

    static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        return compact.count >= 3 && ["-", "*", "_"].contains { compact == String(repeating: $0, count: compact.count) }
    }

    static func listItem(_ line: String) -> (ordered: Bool, text: String)? {
        for marker in ["- ", "* ", "+ ", "• "] where line.hasPrefix(marker) {
            return (false, String(line.dropFirst(marker.count)))
        }
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return (true, "\(digits). " + rest.dropFirst(2))
    }

    static func isTableSeparator(_ line: String) -> Bool {
        let cells = Self.cells(line)
        return !cells.isEmpty && cells.allSatisfy { cell in
            cell.count >= 1 && cell.allSatisfy { "-:".contains($0) } && cell.contains("-")
        }
    }

    static func cells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed.removeFirst()
        }
        if trimmed.hasSuffix("|") {
            trimmed.removeLast()
        }
        return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// A paragraph of nothing but cockpit links becomes a row of buttons.
    static func actions(_ text: String) -> [CockpitMarkdownAction]? {
        guard let expression = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\((cockpit://[^)\s]+)\)"#) else {
            return nil
        }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        let matches = expression.matches(in: text, range: range)
        guard !matches.isEmpty else { return nil }
        let rest = expression.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        guard rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "·|,"))).isEmpty else {
            return nil
        }
        let actions = matches.compactMap { match -> CockpitMarkdownAction? in
            guard let title = Range(match.range(at: 1), in: text), let link = Range(match.range(at: 2), in: text),
                  let url = URL(string: String(text[link]))
            else { return nil }
            return CockpitMarkdownAction(title: String(text[title]), url: url)
        }
        return actions.count == matches.count ? actions : nil
    }
}

extension String {
    var nonEmptyTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
