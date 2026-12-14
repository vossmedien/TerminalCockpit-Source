import AppKit
import SwiftUI

/// Reuses the existing TextKit speech-bubble renderer, with history-specific trusted actions.
struct CockpitSessionHistoryTranscript: NSViewRepresentable {
    let items: [CockpitSessionHistoryItem]
    let open: (CockpitSessionHistoryItem.Source) -> Void
    var reply: ((CockpitSessionHistoryItem) -> Void)?
    var searchMessageID: String?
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
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 16, height: 14)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.heightTracksTextView = false
        text.linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor, .underlineStyle: 0]
        text.delegate = context.coordinator
        text.setAccessibilityLabel("Sessionverlauf · durchgehend auswählbar")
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
        weak var textView: OrchestrationChatBubbleTextView?
        weak var scrollView: NSScrollView?
        private var content: CockpitSessionHistoryTranscript?
        private var rendered: [CockpitSessionHistoryItem] = []
        private var didRender = false
        private var searchMessageID: String?
        private var searchQuery = ""
        private var renderedQuery = ""

        func update(_ content: CockpitSessionHistoryTranscript) {
            self.content = content
            render(content)
            if searchMessageID != content.searchMessageID || searchQuery != content.searchQuery {
                searchMessageID = content.searchMessageID
                searchQuery = content.searchQuery
                if let textView {
                    if searchMessageID == nil {
                        textView.setSelectedRange(NSRange(location: 0, length: 0))
                    }
                    CockpitChatSearchNavigation.select(
                        messageID: searchMessageID, query: searchQuery, in: textView,
                    )
                }
            }
        }

        private func render(_ content: CockpitSessionHistoryTranscript) {
            let excerptChanged = renderedQuery != content.searchQuery
                && content.items.contains { $0.markdown.utf8.count > 16000 }
            guard !didRender || rendered != content.items || excerptChanged, let textView,
                  let scrollView else { return }
            let selection = textView.selectedRange()
            let startAnchor = anchor(selection.location, end: false, in: textView.textStorage)
            let endAnchor = anchor(NSMaxRange(selection), end: true, in: textView.textStorage)
            let origin = scrollView.contentView.bounds.origin
            let atBottom = textView.bounds.maxY - scrollView.documentVisibleRect.maxY < 40
            let followsLatest = !didRender || (selection.length == 0 && (atBottom || textView.hasPendingLatestScroll))
            let reading = followsLatest ? nil : readingPosition(in: textView, scrollView: scrollView)
            let document = CockpitSessionHistoryDocument.render(
                content.items, allowsReply: content.reply != nil, searchQuery: content.searchQuery,
            )
            textView.textStorage?.setAttributedString(document)
            textView.prepareBubbles()
            let start = location(startAnchor, in: document) ?? min(selection.location, document.length)
            let end = location(endAnchor, in: document) ?? min(NSMaxRange(selection), document.length)
            let lostSelection = selection.length > 0
                && (location(startAnchor, in: document) == nil || location(endAnchor, in: document) == nil)
            textView.setSelectedRange(lostSelection ? NSRange(location: 0, length: 0)
                : NSRange(location: start, length: max(0, end - start)))
            rendered = content.items
            renderedQuery = content.searchQuery
            didRender = true
            if followsLatest {
                textView.showLatestAfterLayout()
            } else {
                textView.preserveReadingPositionAfterLayout(readingOrigin(reading, fallback: origin, in: textView))
            }
        }

        private struct ReadingPosition {
            let anchor: Anchor
            let lineOffset: CGFloat
        }

        private func readingPosition(in textView: NSTextView, scrollView: NSScrollView) -> ReadingPosition? {
            guard let manager = textView.layoutManager, let container = textView.textContainer,
                  let storage = textView.textStorage, storage.length > 0 else { return nil }
            manager.ensureLayout(for: container)
            let visible = scrollView.documentVisibleRect.offsetBy(
                dx: -textView.textContainerOrigin.x, dy: -textView.textContainerOrigin.y,
            )
            let glyphs = manager.glyphRange(forBoundingRect: visible, in: container)
            guard glyphs.length > 0 else { return nil }
            let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            var position: ReadingPosition?
            storage.enumerateAttribute(OrchestrationChatDocument.messageID, in: characters) { value, range, stop in
                guard value is String,
                      let captured = self.anchor(range.location, end: false, in: storage) else { return }
                let glyph = manager.glyphRange(
                    forCharacterRange: NSRange(location: range.location, length: 1),
                    actualCharacterRange: nil,
                ).location
                guard glyph < manager.numberOfGlyphs else { return }
                let lineY = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
                    + textView.textContainerOrigin.y
                position = .init(anchor: captured, lineOffset: scrollView.contentView.bounds.origin.y - lineY)
                stop.pointee = true
            }
            return position
        }

        private func readingOrigin(
            _ position: ReadingPosition?,
            fallback: NSPoint,
            in textView: NSTextView,
        ) -> NSPoint {
            guard let position, let manager = textView.layoutManager, let container = textView.textContainer,
                  let storage = textView.textStorage, let character = location(position.anchor, in: storage),
                  character < storage.length else { return fallback }
            manager.ensureLayout(for: container)
            let glyph = manager.glyphRange(
                forCharacterRange: NSRange(location: character, length: 1),
                actualCharacterRange: nil,
            ).location
            guard glyph < manager.numberOfGlyphs else { return fallback }
            let lineY = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
                + textView.textContainerOrigin.y
            return NSPoint(x: fallback.x, y: max(0, lineY + position.lineOffset))
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)),
                  url.scheme?.lowercased() == "cockpit" else { return false }
            // Block historical cockpit commands. Only our header's marked controls are live.
            guard let storage = textView.textStorage, charIndex >= 0, charIndex < storage.length,
                  let control = storage.attribute(
                      CockpitSessionHistoryDocument.action, at: charIndex, effectiveRange: nil,
                  ) as? String,
                  let id = storage.attribute(
                      OrchestrationChatDocument.messageID, at: charIndex, effectiveRange: nil,
                  ) as? String,
                  let content, let item = content.items.first(where: { $0.id == id }) else { return true }
            if control == "copy" {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.markdown, forType: .string)
            } else if control == "open" {
                content.open(item.source)
            } else if control == "reply" {
                content.reply?(item)
            }
            return true
        }

        private struct Anchor {
            let id: String
            let offset: Int
        }

        private func anchor(_ location: Int, end: Bool, in text: NSAttributedString?) -> Anchor? {
            guard let text, text.length > 0, location != NSNotFound else { return nil }
            let position = min(max(0, location - (end ? 1 : 0)), text.length - 1)
            var range = NSRange()
            guard let id = text.attribute(
                OrchestrationChatDocument.messageID, at: position, longestEffectiveRange: &range,
                in: NSRange(location: 0, length: text.length),
            ) as? String else { return nil }
            return Anchor(id: id, offset: max(0, location - range.location))
        }

        private func location(_ anchor: Anchor?, in text: NSAttributedString) -> Int? {
            guard let anchor else { return nil }
            var found: Int?
            text.enumerateAttribute(
                OrchestrationChatDocument.messageID, in: NSRange(location: 0, length: text.length),
            ) { value, range, stop in
                guard value as? String == anchor.id else { return }
                var whole = NSRange()
                _ = text.attribute(
                    OrchestrationChatDocument.messageID, at: range.location, longestEffectiveRange: &whole,
                    in: NSRange(location: 0, length: text.length),
                )
                found = whole.location + min(anchor.offset, whole.length)
                stop.pointee = true
            }
            return found
        }
    }
}
