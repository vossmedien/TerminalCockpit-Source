import SwiftUI

/// The typed answer: words, dictation and an optional picture.
struct AnswerTextSection: View {
    let title: LocalizedStringKey
    @Binding var text: String
    @Binding var picture: ComposerPictureState
    let isWriting: FocusState<Bool>.Binding
    var dictation: DictationFinish?

    var body: some View {
        Section(title) {
            // The microphone sits in the field it fills.
            HStack(alignment: .top, spacing: 8) {
                TextField("Antwort", text: $text, axis: .vertical).lineLimit(3 ... 8).focused(isWriting)
                DictationButton(text: $text, finish: dictation).font(.title3).frame(width: 32, height: 32)
            }
            HStack(spacing: 10) {
                ComposerPictureMenu(state: $picture).buttonStyle(.borderless)
                if picture == .none {
                    Text("Bild anhängen (optional)").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ComposerPicturePreview(state: $picture)
                }
            }
        }
    }
}

/// The one primary button of a typed answer. It stays on the sheet's edge: at half height a row in
/// the list would sit below the fold, out of reach.
struct AnswerSendButton: View {
    let text: String
    let picture: ComposerPictureState
    let sendFailed: Bool
    let send: () -> Void

    var body: some View {
        Button(action: send) {
            Label(sendFailed ? "Erneut senden" : "Senden", systemImage: "paperplane.fill")
                .fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent).tint(Theme.action)
        .disabled(!canSend)
    }

    private var canSend: Bool {
        // A picture still being prepared would be left out of what is sent.
        guard picture != .preparing else { return false }
        return picture.jpeg != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
