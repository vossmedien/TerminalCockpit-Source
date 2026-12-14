import CompanionAPI
import SwiftUI
import UIKit

/// A slim "Fertig" row above a bottom composer while its field is focused. The system's floating
/// keyboard toolbar would cover the composer's send button, so composers use this instead.
struct KeyboardDoneRow: View {
    let isFocused: FocusState<Bool>.Binding

    var body: some View {
        if isFocused.wrappedValue {
            HStack {
                Spacer()
                Button("Fertig") { isFocused.wrappedValue = false }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.paper)
                    .frame(minHeight: 44)
                    .accessibilityHint("Schließt die Tastatur")
            }
        }
    }
}

extension UIApplication {
    func dismissKeyboard() {
        sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

/// Read-only text that can be selected word by word and copied or shared, like in Messages.
/// SwiftUI's `textSelection` only copies whole texts, so this wraps a non-editable `UITextView`.
/// Sessions write Markdown: bold, italics, code and links are rendered, the rest stays as typed.
struct SelectableText: UIViewRepresentable {
    let text: String
    var style: UIFont.TextStyle = .callout
    var lineLimit: Int?
    /// Own bubbles stand on the recipient's colour.
    var color: UIColor = .label
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.dataDetectorTypes = [.link]
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.openFile = { openURL($0) }
        let rendered = Self.rendered(text, style: style, color: color)
        if view.attributedText != rendered {
            view.attributedText = rendered
        }
        view.textContainer.maximumNumberOfLines = lineLimit ?? 0
        view.textContainer.lineBreakMode = lineLimit == nil ? .byWordWrapping : .byTruncatingTail
        view.accessibilityLabel = text
    }

    /// Hugs short texts so chat bubbles stay small, wraps long ones at the offered width.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context _: Context) -> CGSize? {
        let limit = proposal.width.map { $0.isFinite ? $0 : 320 } ?? 320
        let used = Self.rendered(text, style: style, color: color).boundingRect(
            with: CGSize(width: limit, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil,
        ).width
        let width = min(limit, ceil(used) + 1)
        let height = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: ceil(height))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var openFile: ((URL) -> Void)?

        func textView(
            _: UITextView, primaryActionFor item: UITextItem, defaultAction: UIAction,
        ) -> UIAction? {
            guard case let .link(url) = item.content, CompanionFileLink.isLocal(url) else { return defaultAction }
            return UIAction(title: String(localized: "Datei öffnen")) { [weak self] _ in self?.openFile?(url) }
        }
    }
}

extension SelectableText {
    /// Inline Markdown as UIKit attributes; plain text when it does not parse.
    static func rendered(_ text: String, style: UIFont.TextStyle, color: UIColor = .label) -> NSAttributedString {
        let base = UIFont.preferredFont(forTextStyle: style)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible,
        )
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            return NSAttributedString(string: text, attributes: [.font: base, .foregroundColor: color])
        }
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font(for: run.inlinePresentationIntent, base: base),
                .foregroundColor: color,
            ]
            if let link = run.link {
                attributes[.link] = link
            }
            result.append(NSAttributedString(string: piece, attributes: attributes))
        }
        return result
    }

    private static func font(for intent: InlinePresentationIntent?, base: UIFont) -> UIFont {
        guard let intent else { return base }
        if intent.contains(.code) {
            return .monospacedSystemFont(ofSize: base.pointSize * 0.95, weight: .regular)
        }
        var traits: UIFontDescriptor.SymbolicTraits = []
        if intent.contains(.stronglyEmphasized) {
            traits.insert(.traitBold)
        }
        if intent.contains(.emphasized) {
            traits.insert(.traitItalic)
        }
        guard !traits.isEmpty, let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: base.pointSize)
    }
}
