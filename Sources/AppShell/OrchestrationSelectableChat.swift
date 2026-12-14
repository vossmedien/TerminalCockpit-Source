import AppKit
import CoreDomain
import SwiftUI

/// A single native text document: mouse selection can cross messages, metadata and open details.
struct OrchestrationSelectableChat: NSViewRepresentable {
    let messages: [OrchestrationChatMessage]
    let isAnswering: Bool
    let entryProject: (UUID) -> String?
    let perform: @MainActor (CockpitMarkdownAction, UUID?) async -> Bool
    let openSession: (@MainActor (String) -> Void)?
    var reply: ((OrchestrationChatMessage) -> Void)?
    var searchMessageID: UUID?
    var searchQuery = ""

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let text = OrchestrationChatBubbleTextView(frame: .zero, textContainer: nil)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 16, height: 14)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.heightTracksTextView = false
        text.linkTextAttributes = [
            .foregroundColor: NSColor.controlAccentColor,
            .underlineStyle: 0,
        ]
        text.delegate = context.coordinator
        text.setAccessibilityLabel("Chatverlauf · durchgehend auswählbar")
        scroll.documentView = text
        context.coordinator.textView = text
        context.coordinator.scrollView = scroll
        return scroll
    }

    func updateNSView(_: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private struct ReplyActionID: Hashable {
            let messageID: UUID
            let url: URL
        }

        weak var textView: OrchestrationChatBubbleTextView?
        weak var scrollView: NSScrollView?
        private var expanded = Set<UUID>()
        private var content: OrchestrationSelectableChat?
        private var renderedMessages: [OrchestrationChatMessage] = []
        private var renderedAnswering = false
        private var hasRendered = false
        private var submittedReplies = Set<ReplyActionID>()
        private var completedReplies = Set<ReplyActionID>()
        private var searchMessageID: UUID?
        private var searchQuery = ""

        func update(_ content: OrchestrationSelectableChat) {
            self.content = content
            if !hasRendered || content.messages != renderedMessages || content.isAnswering != renderedAnswering {
                render()
            }
            if content.searchMessageID != searchMessageID || content.searchQuery != searchQuery {
                searchMessageID = content.searchMessageID
                searchQuery = content.searchQuery
                if let id = searchMessageID, expanded.insert(id).inserted,
                   content.messages.contains(where: {
                       $0.id == id && ($0.isDeliveryWatchdogLine || DelegationChatPresentation($0.text) != nil)
                   }) {
                    render(force: true)
                }
                if let textView {
                    if searchMessageID == nil {
                        textView.setSelectedRange(NSRange(location: 0, length: 0))
                    }
                    CockpitChatSearchNavigation.select(
                        messageID: searchMessageID?.uuidString, query: searchQuery, in: textView,
                    )
                }
            }
        }

        private func render(force: Bool = false) {
            guard let content, let textView, let scrollView else { return }
            let selection = textView.selectedRange()
            let readingPosition = scrollView.contentView.bounds.origin
            let wasAtBottom = textView.bounds.maxY - scrollView.documentVisibleRect.maxY < 40
            let followsLatest = !hasRendered || (!force && selection.length == 0
                && (wasAtBottom || textView.hasPendingLatestScroll))
            let document = OrchestrationChatDocument.render(
                content.messages, expanded: expanded, isAnswering: content.isAnswering,
                entryProject: content.entryProject,
                allowsReply: content.reply != nil,
            )
            textView.textStorage?.setAttributedString(document)
            textView.prepareBubbles()
            let location = min(selection.location, document.length)
            textView.setSelectedRange(NSRange(
                location: location,
                length: min(selection.length, document.length - location),
            ))
            renderedMessages = content.messages
            renderedAnswering = content.isAnswering
            hasRendered = true
            if followsLatest {
                textView.showLatestAfterLayout()
            } else {
                textView.preserveReadingPositionAfterLayout(readingPosition)
            }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)),
                  url.scheme == "cockpit", let content else { return false }
            let rawID = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "id" })?.value
            let id = rawID.flatMap(UUID.init(uuidString:))
            switch url.host {
            case "chat-reply":
                reply(to: id, in: textView, at: charIndex)
            case "chat-copy":
                if let id, let message = content.messages.first(where: { $0.id == id }) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.text, forType: .string)
                }
            case "chat-details":
                if let id {
                    if !expanded.insert(id).inserted {
                        expanded.remove(id)
                    }
                    render(force: true)
                }
            case "chat-session":
                if let id {
                    content.openSession?(id.uuidString)
                }
            default:
                performAction(url, at: charIndex, in: textView)
            }
            return true
        }

        private func reply(to id: UUID?, in textView: NSTextView, at index: Int) {
            guard let id, let content, let message = content.messages.first(where: { $0.id == id }),
                  textView.textStorage?.attribute(
                      OrchestrationChatDocument.headerAction, at: index, effectiveRange: nil,
                  ) as? String == "reply" else { return }
            content.reply?(message)
        }

        private func performAction(_ url: URL, at index: Int, in textView: NSTextView) {
            guard let content else { return }
            let sourceID = textView.textStorage?.attribute(
                OrchestrationChatDocument.messageID, at: index, effectiveRange: nil,
            ) as? String
            guard let source = content.messages.first(where: { $0.id.uuidString == sourceID }),
                  source.role == .coordinator,
                  let action = CockpitMarkdownAction(title: "", url: url) else { return }
            let replyID = ReplyActionID(messageID: source.id, url: url)
            if case .reply = action.kind {
                // A queued chat can take minutes. One link must not create parallel action batches.
                guard !submittedReplies.contains(replyID), !completedReplies.contains(replyID) else { return }
                submittedReplies.insert(replyID)
            }
            Task {
                let completed = await content.perform(action, source.id)
                if case .reply = action.kind {
                    submittedReplies.remove(replyID)
                    if completed {
                        completedReplies.insert(replyID)
                    }
                }
            }
        }
    }
}
