import CompanionAPI
import SwiftUI

/// The message field below a session, in its project's colour: words, dictation and an optional
/// picture. A message goes out directly and shows its state at the message itself.
struct SessionInstructionField: View {
    let session: CompanionSessionSnapshot
    @Binding var draft: String
    @Binding var picture: ComposerPictureState
    let isComposing: FocusState<Bool>.Binding
    var isSending = false
    let send: () -> Void
    @State private var dictation = DictationFinish()

    private var fill: Color {
        Theme.hue(for: session.group)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ComposerPicturePreview(state: $picture)
            HStack(alignment: .bottom, spacing: 6) {
                ComposerPictureMenu(state: $picture, foreground: Theme.onColor)
                TextField(
                    "", text: $draft,
                    prompt: Text("Nachricht an \(session.displayName) …").foregroundStyle(Theme.onColor.opacity(0.72)),
                    axis: .vertical,
                )
                .lineLimit(1 ... 4)
                .font(.body.weight(.medium))
                .foregroundStyle(Theme.onColor).tint(Theme.onColor)
                .focused(isComposing)
                .frame(minHeight: 46)
                .accessibilityLabel("Nachricht an \(session.displayName)")
                .accessibilityIdentifier("session.composer")
                // Stays with words in the field: taking it away ended the dictation at the first one.
                DictationButton(text: $draft, foreground: Theme.onColor, finish: dictation)
                if canSend {
                    sendButton
                }
            }
            .padding(.leading, 6).padding(.trailing, 7).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(fill))
        }
    }

    private var sendButton: some View {
        Button {
            Task {
                await dictation()
                send()
            }
        } label: {
            Group {
                if isSending {
                    ProgressView().tint(fill)
                } else {
                    Text("Senden").font(.signal(.subheadline, .heavy))
                }
            }
            .foregroundStyle(fill).padding(.horizontal, 16).frame(minHeight: 46)
            .background(Capsule().fill(Theme.onColor))
        }
        .buttonStyle(.plain)
        .disabled(isSending)
        .accessibilityLabel("Senden")
        .accessibilityIdentifier("session.send")
    }

    private var canSend: Bool {
        // A picture still being prepared would be left out of what is sent.
        guard picture != .preparing else { return false }
        return picture.jpeg != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
