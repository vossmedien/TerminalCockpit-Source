import AppKit
import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SessionFeature
import SwiftUI

extension View {
    /// The lifecycle, not its output counter, is passed: only a bound transcript view reads the counter,
    /// so ordinary tiles are not re-evaluated with every throttled output tick (10 Hz per busy tile).
    @ViewBuilder
    func claudeAPITranscript(session: WorkspaceSession, lifecycle: TerminalLifecycleController) -> some View {
        if let binding = ClaudeAPISessionTranscriptModel.binding(for: session) {
            ClaudeAPISessionTranscriptView(binding: binding, lifecycle: lifecycle) { self }
                .id(binding)
        } else {
            self
        }
    }
}

/// Native reading above the unchanged terminal. Input, live output and question controls stay native.
struct ClaudeAPISessionTranscriptView<Console: View>: View {
    let binding: ClaudeAPISessionTranscriptModel.Binding
    let lifecycle: TerminalLifecycleController
    @ViewBuilder let console: () -> Console
    @State private var entries: [ClaudeAPISessionTranscriptModel.Entry] = []
    @State private var consoleOnly = true

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if !consoleOnly, !entries.isEmpty, geometry.size.height >= 260 {
                    ClaudeAPITranscriptText(entries: entries)
                        .frame(maxHeight: .infinity)
                    Divider()
                }
                HStack {
                    Label { Text(verbatim: "Terminal") } icon: { Image(systemName: "terminal") }
                    Spacer()
                    Button {
                        consoleOnly.toggle()
                    } label: {
                        Image(systemName: consoleOnly ? "text.bubble" : "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(consoleOnly ? "Verlauf" : "Terminal")
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, CockpitSpacing.large).padding(.vertical, CockpitSpacing.small)
                console()
                    .padding(CockpitSpacing.medium)
                    .frame(height: !consoleOnly && !entries.isEmpty && geometry.size.height >= 260
                        ? min(160, geometry.size.height * 0.35) : nil)
                    .frame(maxHeight: consoleOnly || entries.isEmpty || geometry.size.height < 260 ? .infinity : nil)
            }
            .background(CockpitColors.surface)
        }
        // Existing terminal output drives cache refreshes; no second timer, process or agent loop.
        .task(id: lifecycle.outputSequence) {
            let captured = binding
            let job = Task.detached(priority: .utility) {
                Task.isCancelled ? nil : ClaudeAPISessionTranscriptModel.read(captured)
            }
            let read = await withTaskCancellationHandler {
                await job.value
            } onCancel: {
                job.cancel()
            }
            guard !Task.isCancelled else { return }
            if let read, read != entries {
                entries = read
            }
        }
    }
}

private struct ClaudeAPITranscriptText: NSViewRepresentable {
    let entries: [ClaudeAPISessionTranscriptModel.Entry]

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
        text.textContainerInset = NSSize(width: CockpitSpacing.large, height: CockpitSpacing.large)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.heightTracksTextView = false
        text.setAccessibilityLabel("Verlauf")
        scroll.documentView = text
        context.coordinator.text = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(entries, scroll: scroll)
    }

    @MainActor
    final class Coordinator {
        weak var text: OrchestrationChatBubbleTextView?
        private var rendered: [ClaudeAPISessionTranscriptModel.Entry]?

        func update(_ entries: [ClaudeAPISessionTranscriptModel.Entry], scroll: NSScrollView) {
            guard rendered != entries, let text else { return }
            let selection = text.selectedRange()
            let selectedText = (text.string as NSString).substring(with: selection)
            let start = anchor(selection.location, end: false, in: text.textStorage)
            let end = anchor(NSMaxRange(selection), end: true, in: text.textStorage)
            let origin = scroll.contentView.bounds.origin
            let follows = rendered == nil || (selection.length == 0
                && (text.bounds.maxY - scroll.documentVisibleRect.maxY < 40 || text.hasPendingLatestScroll))
            let document = ClaudeAPISessionTranscriptModel.document(entries)
            text.textStorage?.setAttributedString(document)
            text.prepareBubbles()
            if let start = location(start, in: document), let end = location(end, in: document) {
                let restored = NSRange(location: start, length: max(0, end - start))
                // A changed tool result must never silently change what a pending Copy selects.
                let unchanged = (document.string as NSString).substring(with: restored) == selectedText
                text.setSelectedRange(unchanged ? restored : NSRange(location: 0, length: 0))
            } else {
                text.setSelectedRange(NSRange(location: 0, length: 0))
            }
            rendered = entries
            if follows {
                text.showLatestAfterLayout()
            } else {
                text.preserveReadingPositionAfterLayout(origin)
            }
        }

        private struct Anchor {
            let id: String
            let offset: Int
        }

        private func anchor(_ location: Int, end: Bool, in text: NSAttributedString?) -> Anchor? {
            guard let text, location != NSNotFound, text.length > 0 else { return nil }
            let position = min(max(0, location - (end ? 1 : 0)), text.length - 1)
            var range = NSRange()
            guard let id = text.attribute(
                OrchestrationChatDocument.messageID, at: position, longestEffectiveRange: &range,
                in: NSRange(location: 0, length: text.length),
            ) as? String else { return nil }
            return Anchor(id: id, offset: location - range.location)
        }

        private func location(_ anchor: Anchor?, in text: NSAttributedString) -> Int? {
            guard let anchor else { return nil }
            var found: Int?
            text.enumerateAttribute(
                OrchestrationChatDocument.messageID, in: NSRange(location: 0, length: text.length),
            ) { value, range, stop in
                guard value as? String == anchor.id else { return }
                found = range.location + min(anchor.offset, range.length)
                stop.pointee = true
            }
            return found
        }
    }
}
