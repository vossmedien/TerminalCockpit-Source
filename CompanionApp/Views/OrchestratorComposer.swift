import CompanionAPI
import SwiftUI
import UIKit

/// The field of a conversation in its recipient's colour. Speech is its main button until there are
/// words to send. A picture comes from Fotos (e.g. a screenshot), the camera or the clipboard and is
/// sent as a downscaled JPEG together with the text.
struct OrchestratorComposer: View {
    let recipient: CompanionRecipient
    @Binding var draft: String
    let isComposing: FocusState<Bool>.Binding
    var projectReplyQuote: Binding<String?>?
    var onSend: (UUID, Bool) -> Void = { _, _ in }
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @Environment(CompanionSync.self) private var sync
    @Environment(ComposerState.self) private var composer
    @State private var picture = ComposerPictureState.none
    @State private var isSending = false
    @State private var refusal: String?

    private var fill: Color {
        sync.fill(of: recipient)
    }

    private var onFill: Color {
        sync.onFill(of: recipient)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            KeyboardDoneRow(isFocused: isComposing)
            notices
            replyQuote
            ComposerPicturePreview(state: $picture, note: pictureNote)
            HStack(alignment: .bottom, spacing: 6) {
                ComposerPictureMenu(state: $picture, foreground: onFill)
                field
                sendOrSpeak
            }
            .padding(.leading, 6).padding(.trailing, 7).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(fill))
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)
        .sensoryFeedback(.impact(weight: .light), trigger: commands.outbox.last?.id)
    }

    private var field: some View {
        TextField(
            "", text: $draft,
            prompt: Text(verbatim: sync.placeholder(for: recipient)).foregroundStyle(onFill.opacity(0.72)),
            axis: .vertical,
        )
        .lineLimit(1 ... 5)
        .font(.body.weight(.medium))
        .foregroundStyle(onFill).tint(onFill)
        .focused(isComposing)
        .frame(minHeight: 46)
        .accessibilityLabel(sync.placeholder(for: recipient))
        .accessibilityIdentifier("orchestrator.composer")
    }

    /// A closed way is named before the tap, and nothing about the words is lost by trying.
    @ViewBuilder private var notices: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            if let line = refusal ?? sync.route(to: recipient, now: context.date).blockedReason {
                Text(verbatim: line).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("composer.blocked")
            }
        }
        if let error = commands.chatCacheError {
            Text(error).font(.caption).foregroundStyle(Theme.paper)
        }
    }

    /// Honest until the orchestrator takes pictures as input: it gets where the file lies on the Mac,
    /// and a session it instructs can open it. A project coordinator is such a session itself.
    private var pictureNote: LocalizedStringKey {
        recipient == .orchestrator
            ? "Der Orchestrator sieht das Bild nicht selbst, er bekommt den Speicherort auf dem Mac."
            : "Der Projektkoordinator bekommt den Speicherort auf dem Mac und öffnet das Bild dort."
    }

    /// The message this one answers, above the field until sent or removed.
    @ViewBuilder private var replyQuote: some View {
        if let quote = replyQuoteText {
            HStack(alignment: .top, spacing: 8) {
                Rectangle().fill(Theme.paper).frame(width: 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Antwort auf").font(.caption2.weight(.semibold)).foregroundStyle(Theme.paper)
                    Text(quote).font(.caption).foregroundStyle(Theme.secondary).lineLimit(2)
                }
                Spacer()
                Button("Zitat entfernen", systemImage: "xmark.circle.fill") { clearReplyQuote() }
                    .labelStyle(.iconOnly).foregroundStyle(Theme.secondary).frame(minWidth: 44, minHeight: 44)
            }
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { isComposing.wrappedValue = true }
        }
    }

    @ViewBuilder private var sendOrSpeak: some View {
        if canSend {
            Button(action: send) {
                Group {
                    if isSending {
                        ProgressView().tint(fill)
                    } else {
                        Text("Senden").font(.signal(.subheadline, .heavy))
                    }
                }
                .foregroundStyle(fill).padding(.horizontal, 16).frame(minHeight: 46)
                .background(Capsule().fill(onFill))
            }
            .buttonStyle(.plain)
            .disabled(isSending)
            .accessibilityLabel("Senden")
            .accessibilityIdentifier("chat.send")
        } else {
            Button {
                composer.openDictation(
                    for: recipient, quote: replyQuoteText, onSent: clearReplyQuote, onKept: { draft = $0 },
                )
            } label: {
                Image(systemName: "mic.fill").font(.title3).fixedSymbol()
                    .foregroundStyle(recipient == .orchestrator ? Theme.onColor : fill)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(recipient == .orchestrator ? Theme.action : onFill))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Diktieren an \(sync.name(of: recipient))")
            .accessibilityIdentifier("chat.mic")
        }
    }

    private var canSend: Bool {
        guard picture != .preparing else { return false }
        return picture.jpeg != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        guard canSend, !isSending else { return }
        let text = Self.answering(replyQuoteText, with: draft.trimmingCharacters(in: .whitespacesAndNewlines))
        isSending = true
        refusal = nil
        Task {
            let outcome = await commands.send(text, image: picture.jpeg, to: recipient)
            isSending = false
            switch outcome {
            case let .refused(reason):
                refusal = reason
            case let .sent(id):
                clearReplyQuote()
                draft = ""
                picture = .none
                composer.select(recipient)
                let dismissedKeyboard = isComposing.wrappedValue
                isComposing.wrappedValue = false
                onSend(id, dismissedKeyboard)
            }
        }
    }

    /// The recipient reads which of its messages this answers.
    static func answering(_ quote: String?, with text: String) -> String {
        guard let quote else { return text }
        let excerpt = quote.count > 200 ? quote.prefix(200) + "…" : Substring(quote)
        return "> " + excerpt.replacingOccurrences(of: "\n", with: " ") + "\n\n" + text
    }

    private var replyQuoteText: String? {
        recipient == .orchestrator ? router.chatReplyQuote : projectReplyQuote?.wrappedValue
    }

    private func clearReplyQuote() {
        if recipient == .orchestrator {
            router.chatReplyQuote = nil
        } else {
            projectReplyQuote?.wrappedValue = nil
        }
    }
}

/// Screenshots are larger than one iCloud record allows; this scales and compresses them to fit.
enum ChatImage {
    /// A small, aspect-preserving copy for display, decoded once.
    static func thumbnail(_ data: Data, maxSide: CGFloat) -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        return image.preparingThumbnail(of: CGSize(width: image.size.width * scale, height: image.size.height * scale))
    }

    static func jpeg(from data: Data, limit: Int = CompanionCommand.maximumImageBytes) -> Data? {
        guard let source = UIImage(data: data) else { return nil }
        for side in [1600.0, 1200.0, 900.0] {
            let scale = min(1, side / max(source.size.width, source.size.height))
            let size = CGSize(width: source.size.width * scale, height: source.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                source.draw(in: CGRect(origin: .zero, size: size))
            }
            for quality in [0.75, 0.55, 0.4] {
                if let jpeg = scaled.jpegData(compressionQuality: quality), jpeg.count <= limit {
                    return jpeg
                }
            }
        }
        return nil
    }
}
