import AppKit
import DesignSystem
import SwiftUI

/// One TextKit document. Session transcripts read like a terminal: monospaced text in a single column, a
/// role line per message and no decoration behind the glyphs. Messages marked
/// `OrchestrationChatDocument.readable` (the orchestrator's chat, TC#134) keep their proportional font in
/// a narrower column, the user's own on the right on a raised bubble.
@MainActor
final class OrchestrationChatBubbleTextView: NSTextView {
    private var retainedStorage: NSTextStorage?
    private var styledWidth: CGFloat = -1
    /// The transcript has no decoration, so the paragraph distance is the whole gap between blocks.
    static let bubbleOverhang: CGFloat = 0
    /// Visible space between two consecutive message blocks.
    static let bubbleGap: CGFloat = 10
    /// A terminal tile can span a 5K window; keep the transcript a readable column instead of
    /// pushing one speaker to each edge of the window.
    private let maximumContentWidth: CGFloat = 980
    private enum ViewportRequest {
        case latest
        case preserve(NSPoint)
        case selection(NSRange)
    }

    private var pendingViewport: ViewportRequest?

    var hasPendingLatestScroll: Bool {
        if case .latest = pendingViewport {
            return true
        }
        return false
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        let ownedContainer = container ?? NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude),
        )
        let storage = container == nil ? NSTextStorage() : nil
        if let storage {
            let layout = NSLayoutManager()
            storage.addLayoutManager(layout)
            layout.addTextContainer(ownedContainer)
        }
        super.init(frame: frameRect, textContainer: ownedContainer)
        retainedStorage = storage
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if styledWidth != newSize.width {
            prepareBubbles()
        }
        if pendingViewport != nil {
            needsLayout = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingViewport != nil {
            needsLayout = true
        }
    }

    func showLatestAfterLayout() {
        pendingViewport = .latest
        needsLayout = true
    }

    func preserveReadingPositionAfterLayout(_ origin: NSPoint) {
        pendingViewport = .preserve(origin)
        needsLayout = true
    }

    func showRangeAfterLayout(_ range: NSRange) {
        pendingViewport = .selection(range)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let request = pendingViewport, window != nil,
              let scroll = enclosingScrollView, let container = textContainer, let manager = layoutManager,
              bounds.width > 0, scroll.contentView.bounds.height > 0,
              scroll.contentView.bounds.width > 0 else { return }
        manager.ensureLayout(for: container)
        let height = max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
            + 2 * textContainerInset.height
        pendingViewport = nil
        setFrameSize(NSSize(width: frame.width, height: max(ceil(height), scroll.contentView.bounds.height)))
        let origin: NSPoint
        switch request {
        case .latest:
            // A selection made while the first layout was pending must not be moved away.
            guard selectedRange().length == 0 else { return }
            origin = NSPoint(x: 0, y: max(0, frame.height - scroll.contentView.bounds.height))
        case let .preserve(position): origin = position
        case let .selection(range):
            scrollRangeToVisible(range)
            showFindIndicator(for: range)
            return
        }
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rects = userBubbleRects().filter { $0.intersects(dirtyRect) }
        if !rects.isEmpty {
            // Resolved per draw, so the surface follows a change between light and dark.
            effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor(CockpitSignal.surfaceRaised).setFill()
                for rect in rects {
                    NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16).fill()
                }
            }
        }
        super.draw(dirtyRect)
    }

    func prepareBubbles() {
        guard let storage = textStorage, let container = textContainer, bounds.width > 0 else { return }
        styledWidth = bounds.width
        let width = availableWidth(container)
        storage.beginEditing()
        storage.enumerateAttribute(
            OrchestrationChatDocument.messageID, in: NSRange(location: 0, length: storage.length),
        ) { value, range, _ in
            guard value is String, let kind = storage.attribute(
                OrchestrationChatDocument.bubbleKind, at: range.location, effectiveRange: nil,
            ) as? String else { return }
            styleMessage(range, kind: kind, width: width, storage: storage)
        }
        storage.endEditing()
        needsDisplay = true
    }
}

extension OrchestrationChatBubbleTextView {
    private func availableWidth(_ container: NSTextContainer) -> CGFloat {
        max(1, container.containerSize.width - 2 * container.lineFragmentPadding)
    }

    /// The message blocks in document order. Tests measure the gaps between them, so the layout rule
    /// and its check cannot drift apart.
    func bubbleFrames() -> [(id: String, kind: String, rect: NSRect)] {
        guard let storage = textStorage, let layout = layoutManager, let container = textContainer else { return [] }
        var frames: [(id: String, kind: String, rect: NSRect)] = []
        storage.enumerateAttribute(
            OrchestrationChatDocument.messageID, in: NSRange(location: 0, length: storage.length),
        ) { value, range, _ in
            guard let id = value as? String, let kind = storage.attribute(
                OrchestrationChatDocument.bubbleKind, at: range.location, effectiveRange: nil,
            ) as? String else { return }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let used = layout.boundingRect(forGlyphRange: glyphs, in: container)
            frames.append((id, kind, NSRect(
                x: textContainerOrigin.x + container.lineFragmentPadding + Self
                    .geometry(width: availableWidth(container)).left,
                y: textContainerOrigin.y + used.minY,
                width: Self.geometry(width: availableWidth(container)).width,
                height: used.height,
            )))
        }
        return frames
    }

    /// One text column for every role, like a terminal: no per-message width, no side alignment.
    static func geometry(width: CGFloat) -> (left: CGFloat, width: CGFloat) {
        let contentWidth = min(980, width)
        return ((width - contentWidth) / 2, contentWidth)
    }

    private func styleMessage(_ range: NSRange, kind: String, width: CGFloat, storage: NSTextStorage) {
        let readable = storage.attribute(
            OrchestrationChatDocument.readable, at: range.location, effectiveRange: nil,
        ) != nil
        let column = readable
            ? Self.readableColumn(range, kind: kind, width: width, storage: storage)
            : Self.geometry(width: width)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = kind == "tool" ? 1 : readable ? 4 : 2
        paragraph.firstLineHeadIndent = column.left
        paragraph.headIndent = column.left
        paragraph.tailIndent = -(width - column.left - column.width)
        paragraph.lineBreakMode = .byWordWrapping
        storage.addAttribute(.paragraphStyle, value: paragraph, range: range)

        let string = storage.string as NSString
        let first = string.paragraphRange(for: NSRange(location: range.location, length: 0))
        let last = string.paragraphRange(for: NSRange(location: max(0, NSMaxRange(range) - 1), length: 0))
        let gap = readable
            ? Self.readableGap + (kind == "user" ? Self.userBubblePadding : 0)
            : 2 * Self.bubbleOverhang + Self.bubbleGap
        let firstStyle = NSMutableParagraphStyle()
        firstStyle.setParagraphStyle(paragraph)
        firstStyle.paragraphSpacingBefore = gap
        storage.addAttribute(.paragraphStyle, value: firstStyle, range: NSIntersectionRange(first, range))
        let lastStyle = NSMutableParagraphStyle()
        lastStyle.setParagraphStyle(first == last ? firstStyle : paragraph)
        lastStyle.paragraphSpacing = gap
        storage.addAttribute(.paragraphStyle, value: lastStyle, range: NSIntersectionRange(last, range))

        if !readable {
            makeMonospaced(range, storage: storage)
        }
    }

    /// The transcript reads like the terminal it belongs to; sizes and emphasis are kept.
    private func makeMonospaced(_ range: NSRange, storage: NSTextStorage) {
        var replacements: [(NSRange, NSFont)] = []
        storage.enumerateAttribute(.font, in: range) { value, runRange, _ in
            guard let font = value as? NSFont else { return }
            let bold = font.fontDescriptor.symbolicTraits.contains(.bold)
            replacements.append((
                runRange,
                NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: bold ? .semibold : .regular),
            ))
        }
        for (runRange, font) in replacements {
            storage.addAttribute(.font, value: font, range: runRange)
        }
    }
}

/// The readable column of the orchestrator's chat.
extension OrchestrationChatBubbleTextView {
    static let readableWidth: CGFloat = 760
    static let readableGap: CGFloat = 9
    static let userBubblePadding: CGFloat = 10
    private static let userBubbleInset: CGFloat = 14

    /// Where a readable message's text sits: the centred column, and for the user's own message only as
    /// wide as its text, at the column's right edge.
    static func readableColumn(
        _ range: NSRange, kind: String, width: CGFloat, storage: NSTextStorage,
    ) -> (left: CGFloat, width: CGFloat) {
        let columnWidth = min(readableWidth, width)
        let left = (width - columnWidth) / 2
        guard kind == "user" else { return (left, columnWidth) }
        let limit = max(1, columnWidth * 0.78 - 2 * userBubbleInset)
        // Measured without the indents an earlier pass set, so a resize does not shrink the bubble.
        let plain = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        plain.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: plain.length))
        let natural = plain.boundingRect(
            with: NSSize(width: limit, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
        ).width
        let textWidth = min(limit, ceil(natural) + 2)
        return (left + columnWidth - userBubbleInset - textWidth, textWidth)
    }

    /// The raised surfaces behind the user's readable messages, in text view coordinates.
    func userBubbleRects() -> [NSRect] {
        guard let storage = textStorage, let layout = layoutManager else { return [] }
        var rects: [NSRect] = []
        storage.enumerateAttribute(
            OrchestrationChatDocument.readable, in: NSRange(location: 0, length: storage.length),
        ) { value, range, _ in
            guard value != nil else { return }
            storage.enumerateAttribute(OrchestrationChatDocument.messageID, in: range) { id, message, _ in
                guard id != nil, storage.attribute(
                    OrchestrationChatDocument.bubbleKind, at: message.location, effectiveRange: nil,
                ) as? String == "user" else { return }
                var used = NSRect.null
                let glyphs = layout.glyphRange(forCharacterRange: message, actualCharacterRange: nil)
                layout.enumerateLineFragments(forGlyphRange: glyphs) { _, usedRect, _, _, _ in
                    used = used.union(usedRect)
                }
                guard !used.isNull else { return }
                rects.append(used.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
                    .insetBy(dx: -Self.userBubbleInset, dy: -Self.userBubblePadding))
            }
        }
        return rects
    }
}
