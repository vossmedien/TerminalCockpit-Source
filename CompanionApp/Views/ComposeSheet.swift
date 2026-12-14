import CompanionAPI
import SwiftUI

/// Everything written from the bar. The sheet takes the recipient's colour, so it is clear before
/// sending where the words go; the name stands large next to it. A message goes out at once, a stop
/// or a release keeps its own confirmation elsewhere (ADR 0056).
struct ComposeSheet: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @Environment(ComposerState.self) private var composer
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isSending = false
    @State private var refusal: String?
    @State private var taskBusy = false
    @State private var taskProjectName: String?
    @State private var dictation = DictationFinish()
    @FocusState private var isWriting: Bool

    private var isTask: Bool {
        composer.mode == .task
    }

    private var fill: Color {
        if composer.mode == .capture {
            return Theme.paper
        }
        return isTask ? taskProjectName.map(Theme.hue(for:)) ?? Theme.paper : sync.fill(of: composer.recipient)
    }

    private var foreground: Color {
        if composer.mode == .capture {
            return Theme.onPaper
        }
        return isTask ? (taskProjectName == nil ? Theme.onPaper : Theme.onColor) : sync.onFill(of: composer.recipient)
    }

    var body: some View {
        @Bindable var composer = composer
        VStack(alignment: .leading, spacing: 12) {
            topRow
            if composer.mode == .capture {
                BoardCaptureForm(
                    draft: $composer.draft, busy: $taskBusy, fill: fill, foreground: foreground,
                )
            } else if isTask {
                NewTaskForm(
                    draft: $composer.draft, projectName: $taskProjectName, busy: $taskBusy, fill: fill,
                    foreground: foreground, preferred: sync.project(for: composer.recipient)?.id,
                )
            } else {
                heading
                editor(text: $composer.draft)
                ComposerPicturePreview(state: $composer.picture)
                if let refusal {
                    Text(refusal).font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("composer.refusal")
                }
                RecipientChips(selection: composer.recipient, foreground: foreground, fill: fill) {
                    composer.select($0)
                    refusal = nil
                }
                actions(picture: $composer.picture, draft: $composer.draft)
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
        .foregroundStyle(foreground)
        .tint(foreground)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(fill.ignoresSafeArea())
        .presentationBackground(fill)
        .animation(.easeOut(duration: 0.28), value: composer.recipient)
        .sensoryFeedback(.selection, trigger: composer.recipient)
        .interactiveDismissDisabled(isSending || taskBusy)
        .onAppear { isWriting = composer.mode == .message }
    }

    private var topRow: some View {
        HStack {
            Button("Abbrechen") { dismiss() }
                .font(.body.weight(.semibold)).frame(minHeight: 44).disabled(isSending || taskBusy)
            Spacer(minLength: 8)
            ComposeModeSwitch(
                mode: Binding(get: { composer.mode }, set: { composer.mode = $0 }),
                foreground: foreground,
            )
        }
    }

    @ViewBuilder private var heading: some View {
        if typeSize.isAccessibilitySize {
            Text(verbatim: sync.placeholder(for: composer.recipient)).font(.signal(.title3, .heavy)).lineLimit(2)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text(composer.recipient == .orchestrator ? "An den" : "An den Lead von").font(.signal(
                    .subheadline,
                    .heavy,
                ))
                Text(verbatim: sync.name(of: composer.recipient))
                    .font(.signal(.largeTitle)).lineLimit(1).minimumScaleFactor(0.5)
                    .accessibilityIdentifier("composer.heading")
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func editor(text: Binding<String>) -> some View {
        ZStack(alignment: .topLeading) {
            if text.wrappedValue.isEmpty {
                Text("Nachricht …").font(.title3.weight(.medium)).opacity(0.62).padding(.top, 8).padding(.leading, 5)
                    .accessibilityHidden(true)
            }
            TextEditor(text: text)
                .font(.title3.weight(.medium)).scrollContentBackground(.hidden)
                .focused($isWriting)
                .accessibilityLabel("Nachricht an \(sync.name(of: composer.recipient))")
                .accessibilityIdentifier("composer.editor")
        }
    }

    private func actions(picture: Binding<ComposerPictureState>, draft: Binding<String>) -> some View {
        HStack(spacing: 8) {
            ComposerPictureMenu(state: picture, foreground: foreground)
            Spacer(minLength: 0)
            DictationButton(text: draft, foreground: foreground, finish: dictation)
            Button(action: send) {
                HStack(spacing: 8) {
                    if isSending {
                        ProgressView().tint(fill)
                    }
                    Text("Senden").font(.signal(.body, .heavy))
                    Image(systemName: "arrow.up").font(.subheadline.weight(.heavy))
                }
                .foregroundStyle(fill).padding(.horizontal, 20).frame(minHeight: 48)
                .background(Capsule().fill(foreground))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .opacity(canSend ? 1 : 0.45)
            .accessibilityLabel("Senden")
            .accessibilityIdentifier("composer.send")
        }
    }

    private var canSend: Bool {
        guard !isSending, composer.picture != .preparing else { return false }
        return composer.picture.jpeg != nil
            || !composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        guard canSend else { return }
        let recipient = composer.recipient
        isSending = true
        refusal = nil
        Task {
            await dictation()
            let text = composer.draft.trimmingCharacters(in: .whitespacesAndNewlines)
            let outcome = await commands.send(text, image: composer.picture.jpeg, to: recipient)
            isSending = false
            switch outcome {
            case let .refused(reason):
                refusal = reason
            case .sent:
                composer.didSend(to: recipient)
                dismiss()
                router.openConversation(recipient)
            }
        }
    }
}

/// "Nachricht" or "Neue Aufgabe" on the sheet's own colour.
private struct ComposeModeSwitch: View {
    @Binding var mode: ComposerState.Mode
    let foreground: Color
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            option(.message, title: "Nachricht")
            option(.task, title: "Neue Aufgabe")
            option(.capture, title: "Ins Board")
        }
        .background(Capsule().fill(foreground.opacity(0.14)))
        .accessibilityElement(children: .contain)
    }

    private func option(_ value: ComposerState.Mode, title: LocalizedStringKey) -> some View {
        Button { mode = value } label: {
            Text(title).font(.subheadline.weight(.bold)).lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background {
                    if mode == value {
                        Capsule().fill(foreground.opacity(0.22))
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(mode == value ? .isSelected : [])
    }
}
