import SwiftUI

/// Speech as the main way in: full screen in the recipient's colour, the words run along, "Senden"
/// ends the dictation and sends. It stays on this iPhone; only the separate live conversation
/// leaves it, and says so.
struct DictationPanel: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @Environment(ComposerState.self) private var composer
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dictation = LocalDictation()
    @State private var levels = [Float](repeating: 0, count: 26)
    @State private var isSending = false
    @State private var refusal: String?
    @State private var keptText = ""

    private var recipient: CompanionRecipient {
        composer.recipient
    }

    private var fill: Color {
        sync.fill(of: recipient)
    }

    private var foreground: Color {
        sync.onFill(of: recipient)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                recipientLabel
                Spacer(minLength: 8)
                Label("Bleibt auf diesem iPhone", systemImage: "iphone").font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.trailing)
            }
            transcript
            DictationLevels(levels: levels, reduceMotion: reduceMotion, foreground: foreground)
                .frame(height: 64).accessibilityHidden(true)
            if let refusal {
                Text(refusal).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Button("Als Entwurf behalten", action: keepAsDraft)
                    .font(.subheadline.weight(.bold)).frame(minHeight: 44)
                    .accessibilityIdentifier("dictation.keep")
            }
            controls
            Button(action: switchToLive) {
                Text("Stattdessen Live-Gespräch mit dem Orchestrator · läuft über OpenAI")
                    .font(.subheadline.weight(.semibold)).underline().multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dictation.live")
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(fill.ignoresSafeArea())
        .interactiveDismissDisabled(isSending)
        .animation(.easeOut(duration: 0.28), value: recipient)
        .task { await dictation.start() }
        // The microphone is free again as soon as the panel is gone.
        .onDisappear { Task { await dictation.cancel() } }
        .onChange(of: dictation.level) { _, level in
            levels = Array(levels.dropFirst()) + [level]
        }
    }

    @ViewBuilder private var recipientLabel: some View {
        if composer.dictationIsLocked {
            Text("An \(sync.name(of: recipient))").font(.signal(.subheadline, .heavy))
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(Capsule().fill(foreground.opacity(0.14)))
        } else {
            Menu {
                ForEach(allRecipients) { candidate in
                    Button(sync.name(of: candidate)) { composer.select(candidate) }
                }
            } label: {
                HStack(spacing: 5) {
                    Text("An \(sync.name(of: recipient))").font(.signal(.subheadline, .heavy)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2.weight(.heavy))
                }
                .foregroundStyle(fill).padding(.horizontal, 14).frame(minHeight: 44)
                .background(Capsule().fill(foreground))
            }
            .accessibilityLabel("Empfänger \(sync.name(of: recipient)), ändern")
            .accessibilityIdentifier("dictation.recipient")
        }
    }

    private var allRecipients: [CompanionRecipient] {
        [.orchestrator] + (sync.orchestrator?.projects ?? [])
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            .map { .lead($0.id) }
    }

    private var transcript: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if dictation.partial.isEmpty, keptText.isEmpty {
                    Text(waitingLine).font(.signal(.title, .heavy)).opacity(0.62)
                } else {
                    Text(verbatim: spokenText).font(.signal(.title, .heavy))
                        .accessibilityIdentifier("dictation.transcript")
                }
                if let error = dictation.error {
                    Text(error).font(.subheadline.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: .infinity)
    }

    private var waitingLine: LocalizedStringKey {
        if dictation.error != nil {
            return "Diktat nicht möglich"
        }
        return dictation.recording ? "Sprich einfach los" : "Mikrofon wird vorbereitet …"
    }

    private var spokenText: String {
        [keptText, dictation.partial].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.title3.weight(.heavy))
                    .frame(width: 68, height: 68).background(Circle().fill(foreground.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .disabled(isSending)
            .accessibilityLabel("Diktat verwerfen")
            Button(action: send) {
                HStack(spacing: 8) {
                    if isSending {
                        ProgressView().tint(fill)
                    }
                    Text("Senden").font(.signal(.title2))
                }
                .foregroundStyle(fill).frame(maxWidth: .infinity, minHeight: 68)
                .background(Capsule().fill(foreground))
            }
            .buttonStyle(.plain)
            .disabled(isSending || spokenText.isEmpty)
            .opacity(spokenText.isEmpty ? 0.45 : 1)
            .accessibilityIdentifier("dictation.send")
        }
    }

    /// Ends the dictation with its final words; a refused message keeps them for another try.
    private func send() {
        guard !isSending else { return }
        isSending = true
        refusal = nil
        Task {
            let last = await dictation.finish()
            keptText = [keptText, last].filter { !$0.isEmpty }.joined(separator: " ")
            guard !keptText.isEmpty else {
                isSending = false
                return
            }
            let target = recipient
            let message = OrchestratorComposer.answering(composer.dictationQuote, with: keptText)
            switch await commands.send(message, image: nil, to: target) {
            case let .refused(reason):
                refusal = reason
                isSending = false
            case .sent:
                let locked = composer.dictationIsLocked
                composer.onDictationSent?()
                composer.select(target)
                dismiss()
                if !locked {
                    router.openConversation(target)
                }
            }
        }
    }

    /// A closed way must not cost the spoken words: they wait in their conversation or the sheet.
    private func keepAsDraft() {
        if let keep = composer.onDictationKept {
            keep(keptText)
            dismiss()
            return
        }
        let target = recipient
        composer.keepInDraft(keptText)
        dismiss()
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            composer.select(target)
            composer.openSheet()
        }
    }

    private func switchToLive() {
        dismiss()
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            router.showsVoice = true
        }
    }
}

/// The real input level as it comes in: a calm line without speech, nothing looping.
private struct DictationLevels: View {
    let levels: [Float]
    let reduceMotion: Bool
    let foreground: Color

    var body: some View {
        if reduceMotion {
            GeometryReader { proxy in
                Capsule().fill(foreground.opacity(0.14)).overlay(alignment: .leading) {
                    Capsule().fill(foreground)
                        .frame(width: proxy.size.width * CGFloat(scaled(levels.last ?? 0)))
                }
            }
            .frame(height: 12).frame(maxHeight: .infinity)
        } else {
            HStack(alignment: .center, spacing: 0) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule().fill(foreground).frame(width: 6, height: max(6, CGFloat(scaled(levels[index])) * 64))
                    if index < levels.count - 1 {
                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    /// RMS of speech sits far below 1; this brings it into view without inventing movement.
    private func scaled(_ level: Float) -> Float {
        min(max(level * 6, 0), 1)
    }
}
