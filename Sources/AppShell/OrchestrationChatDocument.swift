import AppKit
import CockpitInboxFeature
import CoreDomain
import Foundation

@MainActor
enum OrchestrationChatDocument {
    static let messageID = NSAttributedString.Key("CockpitChatMessageID")
    static let bubbleKind = NSAttributedString.Key("CockpitChatBubbleKind")
    static let headerAction = NSAttributedString.Key("CockpitChatHeaderAction")
    /// Marks the orchestrator's chat: the text view keeps its proportional font and draws the user's
    /// own messages as bubbles. Session transcripts never carry it and stay monospaced.
    static let readable = NSAttributedString.Key("CockpitChatReadable")

    static func render(
        _ messages: [OrchestrationChatMessage], expanded: Set<UUID>, isAnswering: Bool,
        entryProject: (UUID) -> String?,
        allowsReply: Bool = false,
    ) -> NSAttributedString {
        let document = NSMutableAttributedString()
        var previousDate: Date?
        let requests = OrchestrationChatMessage.userSessionRequestIDs(in: messages)
        for message in OrchestrationChatMessage.foldingWatchdogRuns(messages, keeping: expanded) {
            if previousDate.map({ !Calendar.current.isDate($0, inSameDayAs: message.createdAt) }) ?? true {
                appendDate(message.createdAt, to: document)
            }
            appendMessage(
                message,
                expanded: expanded,
                entryProject: entryProject,
                allowsReply: allowsReply,
                isInternal: message.isInternalCommunication(userSessionRequests: requests),
                to: document,
            )
            previousDate = message.createdAt
        }
        if isAnswering {
            document.append(CockpitMarkdownAttributedText.inline(
                "Orchestrator antwortet …",
                color: .secondaryLabelColor,
            ))
        }
        return document
    }

    private static func appendDate(_ date: Date, to text: NSMutableAttributedString) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.paragraphSpacingBefore = 10
        paragraph.paragraphSpacing = 12
        text.append(NSAttributedString(
            string: date.formatted(date: .abbreviated, time: .omitted) + "\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ],
        ))
    }

    private static func appendMessage(
        _ message: OrchestrationChatMessage, expanded: Set<UUID>, entryProject: (UUID) -> String?,
        allowsReply: Bool, isInternal: Bool,
        to document: NSMutableAttributedString,
    ) {
        let start = document.length
        appendHeader(message, allowsReply: allowsReply, to: document)
        if let quote = message.quotedMessage {
            document.append(CockpitMarkdownAttributedText.inline(
                "Antwort auf \(quote.displayAuthor) · \(quote.id.uuidString.prefix(8))\n\(quote.text)\n\n",
                font: .systemFont(ofSize: 11), color: .secondaryLabelColor,
            ))
        }
        if let project = message.inReplyTo.flatMap(entryProject) {
            document.append(CockpitMarkdownAttributedText.inline(
                "Zu einem Eintrag von \(project)\n",
                color: .secondaryLabelColor,
            ))
        }
        if let origin = message.sessionOrigin ?? message.originSessionID
            .map({ "Session " + SessionDisplayName.shortID($0) }) {
            document.append(CockpitMarkdownAttributedText.inline("Session: \(origin) "))
            if let id = message.originSessionID {
                document.append(CockpitMarkdownAttributedText.iconLink(
                    "arrow.up.forward.app", label: "Session öffnen", url: url("chat-session", id.rawValue),
                ))
            }
            document.append(NSAttributedString(string: "\n"))
        }
        if let report = DelegationChatPresentation(message.text) {
            appendReport(report, message: message, expanded: expanded.contains(message.id), to: document)
        } else {
            document.append(CockpitMarkdownAttributedText.render(message.relayedBody ?? message.text))
        }
        finishMessage(message, start: start, isInternal: isInternal, in: document)
    }

    private static func finishMessage(
        _ message: OrchestrationChatMessage, start: Int, isInternal: Bool, in document: NSMutableAttributedString,
    ) {
        // Only presentation spacing changes; copying a message still uses its untouched source text.
        while document.length > start,
              (document.string as NSString).substring(with: NSRange(location: document.length - 1, length: 1)) == "\n" {
            document.deleteCharacters(in: NSRange(location: document.length - 1, length: 1))
        }
        document.append(NSAttributedString(string: "\n"))
        let kind = isInternal ? "internal" : (message.role == .user ? "user" : "coordinator")
        document.addAttributes([
            messageID: message.id.uuidString,
            bubbleKind: kind,
            readable: true,
        ], range: NSRange(location: start, length: document.length - start))
        if message.isCockpitEvent {
            document.addAttribute(
                .foregroundColor, value: NSColor.secondaryLabelColor,
                range: NSRange(location: start, length: document.length - start),
            )
        }
        document.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 10)]))
    }

    private static func appendHeader(
        _ message: OrchestrationChatMessage, allowsReply: Bool, to text: NSMutableAttributedString,
    ) {
        let (title, color) = provenance(message)
        text.append(CockpitMarkdownAttributedText.inline(
            title,
            font: .systemFont(ofSize: 13, weight: .semibold),
            color: color,
        ))
        text.append(CockpitMarkdownAttributedText.inline(
            "  ·  \(message.createdAt.formatted(date: .omitted, time: .shortened))  ·  ",
            font: .systemFont(ofSize: 11), color: .secondaryLabelColor,
        ))
        text.append(CockpitMarkdownAttributedText.iconLink(
            "doc.on.doc", label: "Nachricht kopieren", url: url("chat-copy", message.id),
        ))
        if allowsReply {
            text.append(NSAttributedString(string: "  "))
            let action = NSMutableAttributedString(attributedString: CockpitMarkdownAttributedText.iconLink(
                "arrowshape.turn.up.left", label: "Auf diese Nachricht antworten", url: url("chat-reply", message.id),
            ))
            action.addAttribute(headerAction, value: "reply", range: NSRange(location: 0, length: action.length))
            text.append(action)
        }
        text.append(NSAttributedString(string: "\n"))
    }

    private static func provenance(_ message: OrchestrationChatMessage) -> (String, NSColor) {
        if message.isCockpitEvent {
            return ("Interner Cockpit-Eintrag", .secondaryLabelColor)
        }
        if message.provenance == .externalAgentInformation {
            return (message.role == .user ? "Agentenmeldung" : "Orchestrator · intern", .secondaryLabelColor)
        }
        if message.isOperatorTask {
            return (String(localized: "Auftrag eines Agenten", bundle: .main), .secondaryLabelColor)
        }
        if message.role == .user {
            return (
                message.originSessionID != nil || message.sessionOrigin != nil ? "Du · aus der Session" : "Du",
                .secondaryLabelColor,
            )
        }
        if message.reachedSession == true {
            return ("Orchestrator · zugestellt", .systemPurple)
        }
        return ("Orchestrator", .systemPurple)
    }

    private static func appendReport(
        _ report: DelegationChatPresentation, message: OrchestrationChatMessage, expanded: Bool,
        to text: NSMutableAttributedString,
    ) {
        text.append(CockpitMarkdownAttributedText.inline(
            "Delegationsergebnis · \(report.provider) · \(report.outcome)\n",
            font: .systemFont(ofSize: 14, weight: .semibold), color: .systemTeal,
        ))
        if !report.excerpt.isEmpty {
            text.append(CockpitMarkdownAttributedText.inline(
                "Ergebnis (Auszug)\n",
                font: .systemFont(ofSize: 11, weight: .semibold),
            ))
            text.append(CockpitMarkdownAttributedText.render(report.excerpt))
        }
        if let next = report.nextStep {
            text.append(CockpitMarkdownAttributedText.inline(
                "Nächster Schritt\n",
                font: .systemFont(ofSize: 11, weight: .semibold),
            ))
            text.append(CockpitMarkdownAttributedText.render(next))
        }
        text.append(CockpitMarkdownAttributedText.link(
            expanded ? "▾ Details schließen" : "▸ Details · vollständige Originalmeldung",
            url: url("chat-details", message.id),
        ))
        text.append(NSAttributedString(string: "\n\n"))
        if expanded {
            text.append(CockpitMarkdownAttributedText.render(report.original))
        }
    }

    static func url(_ host: String, _ id: UUID) -> URL? {
        var url = URLComponents()
        url.scheme = "cockpit"
        url.host = host
        url.queryItems = [.init(name: "id", value: id.uuidString)]
        return url.url
    }
}
