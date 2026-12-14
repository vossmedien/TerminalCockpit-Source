import AppKit
import CockpitInboxFeature
import Foundation

/// The existing Markdown blocks as one attributed string, so selection crosses every paragraph.
@MainActor
enum CockpitMarkdownAttributedText {
    static func render(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for block in CockpitMarkdownDocument(text).blocks {
            result.append(renderBlock(block))
            result.append(NSAttributedString(string: "\n\n"))
        }
        return result
    }

    private static func renderBlock(_ block: CockpitMarkdownDocument.Block) -> NSAttributedString {
        switch block {
        case let .heading(level, text):
            inline(text, font: .systemFont(ofSize: level <= 2 ? 16 : 14, weight: .semibold))
        case let .paragraph(text): inline(text)
        case let .list(ordered, items): renderList(items, ordered: ordered)
        case let .code(_, text):
            NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.12),
            ])
        case let .quote(text): inline("│ " + text, color: .secondaryLabelColor)
        case let .table(header, rows): renderTable(header, rows: rows)
        case .rule: inline("────────────────", color: .separatorColor)
        case let .actions(actions): renderActions(actions)
        }
    }

    private static func renderList(_ items: [String], ordered: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n"))
            }
            let depth = item.prefix { $0 == " " }.count / 2
            let marker = ordered ? "" : "• "
            result.append(inline(String(repeating: "  ", count: depth) + marker
                    + item.trimmingCharacters(in: .whitespaces)))
        }
        return result
    }

    private static func renderTable(_ header: [String], rows: [[String]]) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: inline(
            header.joined(separator: "  |  "), font: .systemFont(ofSize: 13, weight: .semibold),
        ))
        for row in rows {
            result.append(NSAttributedString(string: "\n"))
            result.append(inline(row.joined(separator: "  |  ")))
        }
        return result
    }

    private static func renderActions(_ actions: [CockpitMarkdownAction]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, action) in actions.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "   "))
            }
            result.append(link(action.title, url: actionURL(action)))
        }
        return result
    }

    static func inline(
        _ text: String, font: NSFont = .systemFont(ofSize: 13), color: NSColor = .labelColor,
    ) -> NSAttributedString {
        let parsed = CockpitMarkdownText.attributed(text)
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var displayFont = font
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    displayFont = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
                } else {
                    if intent.contains(.stronglyEmphasized) {
                        displayFont = NSFontManager.shared.convert(displayFont, toHaveTrait: .boldFontMask)
                    }
                    if intent.contains(.emphasized) {
                        displayFont = NSFontManager.shared.convert(displayFont, toHaveTrait: .italicFontMask)
                    }
                }
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: displayFont, .foregroundColor: color]
            if let url = run.link {
                attributes[.link] = url
            }
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return result
    }

    static func link(_ title: String, url: URL?) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.controlAccentColor,
        ]
        if let url {
            attributes[.link] = url
        }
        return NSAttributedString(string: title, attributes: attributes)
    }

    static func iconLink(_ symbol: String, label: String, url: URL?) -> NSAttributedString {
        let attachment = NSTextAttachment()
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
        attachment.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(configuration)
        attachment.bounds = NSRect(x: 0, y: -2, width: 12, height: 12)
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.toolTip, value: label, range: NSRange(location: 0, length: result.length))
        if let url {
            result.addAttribute(.link, value: url, range: NSRange(location: 0, length: result.length))
        }
        return result
    }

    private static func actionURL(_ action: CockpitMarkdownAction) -> URL? {
        var url = URLComponents()
        url.scheme = "cockpit"
        switch action.kind {
        case let .reply(text):
            url.host = "antwort"
            url.queryItems = [.init(name: "text", value: text)]
        case let .openSession(name):
            url.host = "oeffnen"
            url.queryItems = [.init(name: "session", value: name)]
        }
        return url.url
    }
}
