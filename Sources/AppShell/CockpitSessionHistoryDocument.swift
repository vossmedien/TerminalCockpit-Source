import AppKit
import CockpitInboxFeature
import Foundation

/// History uses one native document, so mouse selection crosses message and source boundaries.
@MainActor
enum CockpitSessionHistoryDocument {
    static let action = NSAttributedString.Key("CockpitHistoryControl")

    static func render(
        _ items: [CockpitSessionHistoryItem], allowsReply: Bool = false, searchQuery: String = "",
    ) -> NSAttributedString {
        let document = NSMutableAttributedString()
        var previousDate: Date?
        for item in items {
            if previousDate.map({ !Calendar.current.isDate($0, inSameDayAs: item.time.date) }) ?? true {
                document.append(metadata(item.time.date.formatted(date: .abbreviated, time: .omitted) + "\n\n"))
            }
            let start = document.length
            document.append(metadata(item.source.project + " · " + item.source.session + "\n", strong: true))
            let account = item.source.account.map { " · " + $0 } ?? ""
            document.append(metadata(item.origin.title + " · " + item.source.provider + account + "\n"))
            document.append(metadata(item.time.label + "   "))
            appendControl("copy", symbol: "doc.on.doc", label: "Nachricht kopieren", item: item, to: document)
            document.append(NSAttributedString(string: "   "))
            appendControl("open", symbol: "arrow.up.right.square", label: "Session öffnen", item: item, to: document)
            if allowsReply {
                document.append(NSAttributedString(string: "   "))
                appendControl(
                    "reply",
                    symbol: "arrowshape.turn.up.left",
                    label: "Auf diese Nachricht antworten",
                    item: item,
                    to: document,
                )
            }
            document.append(NSAttributedString(string: "\n\n"))
            document.append(CockpitMarkdownAttributedText.render(
                visibleText(item.markdown, bounded: allowsReply, query: searchQuery),
            ))
            if case let .outgoing(_, delivery) = item.origin, let detail = delivery.detail, !detail.isEmpty {
                document.append(metadata(detail + "\n"))
            }
            document.addAttributes([
                OrchestrationChatDocument.messageID: item.id,
                OrchestrationChatDocument.bubbleKind: item.origin.bubbleKind,
            ], range: NSRange(location: start, length: document.length - start))
            document.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 10)]))
            previousDate = item.time.date
        }
        return document
    }

    private static func visibleText(_ text: String, bounded: Bool, query: String) -> String {
        guard bounded, text.utf8.count > 16000, text.count > 16000 else { return text }
        let match = query.isEmpty ? nil : text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
        let focus = match?.lowerBound ?? text.startIndex
        let start = text.index(focus, offsetBy: -4000, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(start, offsetBy: 16000, limitedBy: text.endIndex) ?? text.endIndex
        return "Anzeige gekürzt · Kopieren enthält die vollständige Nachricht\n\n"
            + (start == text.startIndex ? "" : "…") + text[start ..< end] + (end == text.endIndex ? "" : "…")
    }

    private static func metadata(_ text: String, strong: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: strong ? 13 : 11, weight: strong ? .semibold : .regular),
            .foregroundColor: strong ? NSColor.labelColor : NSColor.secondaryLabelColor,
        ])
    }

    private static func appendControl(
        _ control: String, symbol: String, label: String, item: CockpitSessionHistoryItem,
        to document: NSMutableAttributedString,
    ) {
        var components = URLComponents()
        components.scheme = "cockpit"
        components.host = "history-" + control
        components.queryItems = [.init(name: "id", value: item.id)]
        let icon = NSMutableAttributedString(attributedString: CockpitMarkdownAttributedText.iconLink(
            symbol, label: label, url: components.url,
        ))
        // Only controls inserted here may invoke a history action. Markdown cannot mint this attribute.
        icon.addAttribute(action, value: control, range: NSRange(location: 0, length: icon.length))
        document.append(icon)
    }
}
