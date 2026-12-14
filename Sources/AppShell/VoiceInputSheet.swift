import DesignSystem
import Foundation
import SwiftUI

struct VoiceInputBar: View {
    @Bindable var controller: VoiceInputController
    @AppStorage(VoiceInputSettingsSection.liveTypingKey) private var typesLive = true
    let sessionName: String
    let retry: () -> Void
    let stopAndInsert: () -> Void
    let stopAndSend: () -> Void
    let dismiss: () -> Void

    var body: some View {
        Group {
            switch controller.phase {
            case .requestingPermission:
                preparingContent
            case .recording:
                recordingContent
            case .processing, .preview:
                processingContent
            case .failed:
                failureContent
            case .idle:
                EmptyView()
            }
        }
        .padding(CockpitSpacing.medium)
        .frame(maxWidth: 620)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
        .shadow(color: .black.opacity(0.24), radius: 20, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Diktat für \(sessionName)")
        .accessibilityValue(VoiceInputAccessibilityPresentation.sheetValue(controller))
    }

    private var preparingContent: some View {
        HStack(spacing: CockpitSpacing.medium) {
            ProgressView()
                .controlSize(.small)
            statusIdentity(
                title: String(localized: "Mikrofon wird vorbereitet …", bundle: .main),
                detail: sessionName,
            )
            Spacer(minLength: CockpitSpacing.medium)
            cancelButton
        }
    }

    private var recordingContent: some View {
        HStack(spacing: CockpitSpacing.medium) {
            recordingIndicator
            statusIdentity(
                title: typesLive
                    ? String(localized: "Diktat läuft · tippt live mit", bundle: .main)
                    : controller.preciseLocalTranscriptionEnabled
                    ? String(localized: "Diktat läuft · präzise lokal", bundle: .main)
                    : String(localized: "Diktat läuft", bundle: .main),
                detail: formattedDuration(at: Date()),
            )
            VoiceInputWaveform(level: controller.inputLevel)
                .frame(maxWidth: .infinity)
            cancelButton
            Button(
                typesLive
                    ? String(localized: "Einfügen", bundle: .main)
                    : String(localized: "Transkribieren und einfügen", bundle: .main),
                systemImage: "stop.fill",
                action: stopAndInsert,
            )
            .labelStyle(.iconOnly)
            .buttonStyle(CockpitIconButtonStyle())
            .help(typesLive
                ? String(localized: "Aufnahme stoppen; der live getippte Text bleibt in der Eingabe", bundle: .main)
                : String(localized: "Aufnahme stoppen, transkribieren und in die Eingabe einfügen", bundle: .main))
            .accessibilityLabel(String(
                localized: "Transkribieren und einfügen",
                bundle: .main,
            ))
            Button(
                String(localized: "Transkribieren und senden", bundle: .main),
                systemImage: "arrow.up",
                action: stopAndSend,
            )
            .labelStyle(.iconOnly)
            .buttonStyle(CockpitIconButtonStyle(isActive: true))
            .help(String(localized: "Aufnahme stoppen, transkribieren und direkt senden", bundle: .main))
            .accessibilityLabel(String(localized: "Transkribieren und senden", bundle: .main))
        }
    }

    private var processingContent: some View {
        HStack(spacing: CockpitSpacing.medium) {
            ProgressView()
                .controlSize(.small)
            statusIdentity(
                title: processingTitle,
                detail: sessionName,
            )
            Spacer(minLength: CockpitSpacing.medium)
            cancelButton
        }
    }

    private var failureContent: some View {
        HStack(spacing: CockpitSpacing.medium) {
            Image(systemName: "exclamationmark.mic.fill")
                .foregroundStyle(CockpitSignal.actionText)
            statusIdentity(
                title: String(localized: "Diktat nicht verfügbar", bundle: .main),
                detail: controller.failureMessage ?? String(localized: "Unbekannter Fehler", bundle: .main),
            )
            Spacer(minLength: CockpitSpacing.medium)
            Button(String(localized: "Schließen", bundle: .main), systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(CockpitIconButtonStyle())
            Button(String(localized: "Erneut versuchen", bundle: .main), systemImage: "arrow.clockwise", action: retry)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
    }

    private var processingTitle: String {
        switch controller.processingStage {
        case .recordingLimitReached:
            String(localized: "Diktat wird abgeschlossen …", bundle: .main)
        case .finalizingLiveTranscript:
            String(localized: "Live-Transkript wird abgeschlossen …", bundle: .main)
        case .preparingPrecisionModel:
            String(localized: "Lokales Präzisionsmodell wird vorbereitet …", bundle: .main)
        case .preciseLocalTranscription:
            String(localized: "Diktat wird präzise lokal transkribiert …", bundle: .main)
        case .appleSpeechFallback:
            String(localized: "Apple Speech wird als Fallback verwendet …", bundle: .main)
        }
    }

    private var recordingIndicator: some View {
        Circle()
            .fill(CockpitSignal.action)
            .frame(width: 10, height: 10)
            .symbolEffect(.pulse)
            .accessibilityHidden(true)
    }

    private var cancelButton: some View {
        Button(String(localized: "Diktat verwerfen", bundle: .main), systemImage: "xmark", action: dismiss)
            .labelStyle(.iconOnly)
            .buttonStyle(CockpitIconButtonStyle())
            .help(String(localized: "Aufnahme und Transkript verwerfen", bundle: .main))
    }

    private func statusIdentity(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.callout.weight(.semibold)).foregroundStyle(CockpitSignal.paper)
            Text(detail)
                .font(.caption.monospacedDigit())
                .foregroundStyle(CockpitSignal.secondary)
                .lineLimit(1)
        }
    }

    private func formattedDuration(at date: Date) -> String {
        let elapsed = max(0, Int(date.timeIntervalSince(controller.recordingStartedAt ?? date)))
        return String(format: "%d:%02d", elapsed / 60, elapsed % 60)
    }
}

struct VoiceInputWaveform: View {
    let level: Double

    var body: some View {
        GeometryReader { proxy in
            HStack(alignment: .center, spacing: 2) {
                ForEach(0 ..< barCount(width: proxy.size.width), id: \.self) { index in
                    Capsule()
                        .fill(CockpitSignal.info.opacity(0.82))
                        .frame(width: 2, height: barHeight(index: index, availableHeight: proxy.size.height))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .animation(.interpolatingSpring(stiffness: 260, damping: 18), value: level)
        }
        .frame(height: 28)
        .accessibilityHidden(true)
    }

    private func barCount(width: CGFloat) -> Int {
        max(12, min(48, Int(width / 4)))
    }

    private func barHeight(index: Int, availableHeight: CGFloat) -> CGFloat {
        let safeLevel = min(1, max(0, level))
        let variation = 0.58 + (sin(Double(index) * 1.37) + 1) * 0.21
        return max(3, min(availableHeight, availableHeight * max(0.12, safeLevel * variation)))
    }
}
