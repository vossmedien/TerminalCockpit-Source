import SwiftUI

/// Full-screen conversation with the orchestrator on the Mac.
struct VoiceModeView: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @State private var conversation: VoiceConversation?

    var body: some View {
        ZStack {
            VoiceBackdrop()
            if let conversation {
                content(conversation)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            let conversation = VoiceConversation(sync: sync, commands: commands)
            self.conversation = conversation
            if let scripted = CompanionRouter.argument("--voice-say") {
                await conversation.say(scripted)
            } else {
                await conversation.listen()
            }
        }
        .onDisappear { Task { await conversation?.stop() } }
    }

    private func content(_ conversation: VoiceConversation) -> some View {
        VStack(spacing: 20) {
            Label("Orchestrator · \(sync.heartbeat?.macName ?? "Mac")", systemImage: "waveform")
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 1))
            Text("Mit dem Orchestrator sprechen").font(.title3.weight(.light)).foregroundStyle(.white.opacity(0.85))
            Spacer(minLength: 0)
            VoiceOrb(phase: conversation.phase, level: conversation.level)
                .frame(height: 360)
                .background(alignment: .bottom) {
                    Ellipse()
                        .fill(RadialGradient(
                            colors: [Theme.action.opacity(0.16), Theme.info.opacity(0.08), .clear],
                            center: .center,
                            startRadius: 0,
                            endRadius: 160,
                        ))
                        .frame(width: 300, height: 40)
                        .blur(radius: 12)
                        .offset(y: 10)
                }
                .contentShape(Circle())
                .onTapGesture { Task { await conversation.tap() } }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Tippen beendet deinen Satz oder unterbricht die Antwort")
            Text(stateLabel(conversation.phase)).font(.subheadline).foregroundStyle(.secondary)
            Text((try? AttributedString(markdown: caption(conversation), options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
            ))) ?? AttributedString(caption(conversation)))
                .font(.title3.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal)
                .frame(minHeight: 120, alignment: .top)
                .contentTransition(.opacity)
            Spacer()
            controls(conversation)
        }
        .padding()
        .foregroundStyle(.white)
    }

    private func controls(_ conversation: VoiceConversation) -> some View {
        HStack(spacing: 44) {
            RoundControl(
                title: conversation.isMuted ? "Ton an" : "Stumm",
                symbol: conversation.isMuted ? "mic.slash.fill" : "mic.fill",
            ) {
                Task { await conversation.setMuted(!conversation.isMuted) }
            }
            RoundControl(title: "Beenden", symbol: "phone.down.fill", tint: Theme.action) {
                Task { await conversation.stop() }
                dismiss()
            }
            RoundControl(title: "Tastatur", symbol: "keyboard") {
                Task { await conversation.stop() }
                dismiss()
                router.openConversation(.orchestrator)
            }
        }
    }

    private func caption(_ conversation: VoiceConversation) -> String {
        switch conversation.phase {
        case .speaking: conversation.reply
        case let .failed(message): message
        default: conversation.transcript
        }
    }

    private func stateLabel(_ phase: VoiceConversation.Phase) -> String {
        switch phase {
        case .idle: String(localized: "Bereit – tippe zum Sprechen")
        case .listening: String(localized: "Hört zu")
        case .thinking: String(localized: "Orchestrator denkt …")
        case .speaking: String(localized: "Spricht")
        case .failed: String(localized: "Unterbrochen – tippe für einen neuen Versuch")
        }
    }
}

struct RoundControl: View {
    let title: LocalizedStringKey
    let symbol: String
    var tint: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title2)
                    .frame(width: 66, height: 66)
                    .background {
                        if let tint {
                            Circle().fill(tint).shadow(color: tint.opacity(0.3), radius: 8)
                        } else {
                            Circle().fill(.ultraThinMaterial)
                                .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                        }
                    }
                Text(title).font(.caption)
            }
        }
        .buttonStyle(.plain)
    }
}

/// Near-black with a faint nebula, behind voice mode.
struct VoiceBackdrop: View {
    var body: some View {
        ZStack {
            Color(red: 0.02, green: 0.03, blue: 0.06)
            RadialGradient(
                colors: [Color(red: 0.35, green: 0.1, blue: 0.4).opacity(0.45), .clear],
                center: UnitPoint(x: 0.2, y: 0.3),
                startRadius: 0,
                endRadius: 380,
            )
            RadialGradient(
                colors: [Theme.info.opacity(0.25), .clear],
                center: UnitPoint(x: 0.85, y: 0.55),
                startRadius: 0,
                endRadius: 360,
            )
        }
        .ignoresSafeArea()
    }
}

/// Lets a form end a running dictation before it sends, so the last words go out with the text.
@MainActor
final class DictationFinish {
    fileprivate var run: (() async -> Void)?

    func callAsFunction() async {
        await run?()
    }
}

/// Mic button for text fields: dictates into the field, never sends.
struct DictationButton: View {
    @Binding var text: String
    var foreground = Theme.paper
    var finish: DictationFinish?
    @State private var transcriber: LiveTranscriber?
    @State private var prefix = ""
    @State private var failureMessage: String?

    var body: some View {
        Button {
            Task { await toggle() }
        } label: {
            Image(systemName: transcriber == nil ? "mic" : "stop.fill").font(.headline)
                .foregroundStyle(foreground).frame(width: 44, height: 44)
                .background(Circle().fill(foreground.opacity(transcriber == nil ? 0.14 : 0.28)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(transcriber == nil ? "Diktieren" : "Diktat beenden")
        .onAppear { finish?.run = stopListening }
        // Sent or cleared while still listening: later words would bring the sent text back.
        .onChange(of: text) { _, current in
            guard current.isEmpty, let transcriber else { return }
            self.transcriber = nil
            Task { await transcriber.cancel() }
        }
        // A recorder nobody sees must not keep the microphone (e.g. after leaving the chat).
        .onDisappear {
            guard let transcriber else { return }
            self.transcriber = nil
            Task { await transcriber.cancel() }
        }
        .alert("Diktat beendet", isPresented: Binding(
            get: { failureMessage != nil },
            set: {
                if !$0 {
                    failureMessage = nil
                }
            },
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failureMessage ?? "")
        }
    }

    private func stopListening() async {
        guard let transcriber else { return }
        let transcript = await transcriber.finish()
        guard self.transcriber === transcriber else { return }
        text = [prefix, transcript].filter { !$0.isEmpty }.joined(separator: " ")
        self.transcriber = nil
    }

    private func toggle() async {
        if transcriber != nil {
            await stopListening()
            return
        }
        let transcriber = LiveTranscriber()
        prefix = text
        failureMessage = nil
        self.transcriber = transcriber
        transcriber.onTranscript = { [weak transcriber] spoken in
            guard let transcriber, self.transcriber === transcriber else { return }
            text = [prefix, spoken].filter { !$0.isEmpty }.joined(separator: " ")
        }
        transcriber.onFailure = { [weak transcriber] message in
            guard let transcriber, self.transcriber === transcriber else { return }
            self.transcriber = nil
            failureMessage = message
        }
        do {
            try await transcriber.start()
        } catch {
            if self.transcriber === transcriber {
                self.transcriber = nil
                if !(error is CancellationError) {
                    failureMessage = error.localizedDescription
                }
            }
        }
    }
}
