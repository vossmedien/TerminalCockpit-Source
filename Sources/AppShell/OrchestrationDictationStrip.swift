import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Visible recording state in the chat composer: what is heard, how long, and cancel, insert or send.
struct OrchestrationDictationStrip: View {
    let controller: VoiceInputController
    let retry: () -> Void
    /// Whom the dictation is for, when it is not the orchestrator.
    var title: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Moves the recording time on even in silence, only while recording.
    @State private var tick = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            switch controller.phase {
            case .requestingPermission:
                status(String(localized: "Mikrofon wird vorbereitet …", bundle: .main), busy: true)
                HStack { Spacer(); cancelButton }
            case .recording:
                recording
            case .processing, .preview:
                status(String(localized: "Wird transkribiert …", bundle: .main), busy: true)
                HStack { Spacer(); cancelButton }
            case .failed:
                Label(controller.failureMessage ?? "", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(CockpitSignal.actionText)
                HStack {
                    Spacer()
                    Button(String(localized: "Schließen", bundle: .main)) { controller.cancel() }
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    Button(String(localized: "Erneut versuchen", bundle: .main), action: retry)
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                }
            case .idle:
                EmptyView()
            }
        }
        .padding(CockpitSpacing.medium)
        // The band pattern (`CockpitSignalBand`): card colour with a hairline, so the raised capsules
        // stand out; on the raised colour they would read as plain text.
        .cockpitSignalSurface(radius: CockpitRadius.tile)
        .task(id: controller.phase) {
            while controller.phase == .recording, !Task.isCancelled {
                tick = Date()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title ?? String(localized: "Diktat an den Orchestrator", bundle: .main))
        .accessibilityValue(VoiceInputAccessibilityPresentation.sheetValue(controller))
    }

    private var recording: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            HStack(spacing: CockpitSpacing.small) {
                // Recording reads as the error/attention text colour; the coral fill stays for "your turn".
                Circle().fill(CockpitSignal.actionText).frame(width: 10, height: 10)
                    .phaseAnimator([1.0, 0.35]) { dot, opacity in dot.opacity(reduceMotion ? 1 : opacity) }
                    animation: { _ in .easeInOut(duration: 0.8) }
                    .accessibilityHidden(true)
                Text(elapsed(at: tick)).font(.callout.monospacedDigit()).foregroundStyle(CockpitSignal.paper)
                VoiceInputWaveform(level: controller.inputLevel).frame(maxWidth: .infinity)
            }
            Text(controller.partialTranscript.isEmpty
                ? String(localized: "Sprich jetzt …", bundle: .main) : controller.partialTranscript)
                .font(.callout).foregroundStyle(CockpitSignal.secondary).lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: CockpitSpacing.small) {
                Spacer()
                cancelButton
                Button(String(localized: "Einfügen", bundle: .main)) { controller.stop(deliveryAction: .insert) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .help(String(
                        localized: "Text ins Eingabefeld übernehmen, um ihn vor dem Senden zu prüfen",
                        bundle: .main,
                    ))
                Button(String(localized: "Senden", bundle: .main)) { controller.stop(deliveryAction: .send) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    private var cancelButton: some View {
        Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { controller.cancel() }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .keyboardShortcut(.cancelAction)
    }

    private func status(_ title: String, busy: Bool) -> some View {
        HStack(spacing: CockpitSpacing.small) {
            if busy {
                ProgressView().scaleEffect(0.5).frame(width: 16, height: 16)
            }
            Text(title).font(.callout).foregroundStyle(CockpitSignal.secondary)
        }
    }

    private func elapsed(at date: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(controller.recordingStartedAt ?? date)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
