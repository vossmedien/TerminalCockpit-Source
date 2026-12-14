import CockpitInboxFeature
import Foundation
import ReleaseChannelFeature
import VoiceInputFeature

enum VoiceInputAccessibilityPresentation {
    static func phaseTitle(_ phase: VoiceInputController.Phase) -> String {
        switch phase {
        case .idle: String(localized: "Diktat nicht aktiv", bundle: .main)
        case .requestingPermission: String(localized: "macOS-Freigabe wird geprüft", bundle: .main)
        case .recording: String(localized: "Aufnahme läuft", bundle: .main)
        case .processing: String(localized: "Diktat wird lokal verarbeitet", bundle: .main)
        case .preview: String(localized: "Transkriptvorschau bereit", bundle: .main)
        case .failed: String(localized: "Diktat nicht verfügbar", bundle: .main)
        }
    }

    @MainActor
    static func sheetValue(_ controller: VoiceInputController) -> String {
        sheetValue(
            phase: controller.phase,
            requestedLocaleIdentifier: controller.requestedLocaleIdentifier,
            effectiveLocaleIdentifier: controller.effectiveLocaleIdentifier,
            inputDeviceName: controller.inputDeviceName,
            processingStage: controller.phase == .processing ? controller.processingStage : nil,
            preciseLocalTranscriptionEnabled: controller.preciseLocalTranscriptionEnabled,
        )
    }

    static func sheetValue(
        phase: VoiceInputController.Phase,
        requestedLocaleIdentifier: String?,
        effectiveLocaleIdentifier: String?,
        inputDeviceName: String?,
        processingStage: VoiceInputProcessingStage? = nil,
        preciseLocalTranscriptionEnabled: Bool = false,
    ) -> String {
        [
            phaseTitle(phase),
            processingStage.map(stageValue),
            preciseLocalTranscriptionEnabled
                ? String(localized: "Präziser lokaler Endlauf aktiv", bundle: .main)
                : nil,
            localeValue(String(localized: "Angefordert", bundle: .main), requestedLocaleIdentifier),
            localeValue(String(localized: "Tatsächlich verwendet", bundle: .main), effectiveLocaleIdentifier),
            inputDeviceName.map { String(localized: "Audioeingang \($0)", bundle: .main) },
        ]
        .compactMap(\.self)
        .joined(separator: ". ")
    }

    static func liveTranscriptValue(_ transcript: String) -> String {
        transcript.isEmpty ? String(localized: "Noch kein Text erkannt", bundle: .main) : transcript
    }

    static func previewHint(isEmpty: Bool) -> String {
        isEmpty
            ? String(localized: "Füge zuerst Text ein oder starte das Diktat erneut", bundle: .main)
            : String(
                localized: "Der Text kann korrigiert und danach ohne automatisches Enter eingefügt werden",
                bundle: .main,
            )
    }

    private static func localeValue(_ label: String, _ identifier: String?) -> String? {
        identifier.map {
            String(
                localized: "\(label): \(Locale.autoupdatingCurrent.localizedString(forIdentifier: $0) ?? $0)",
                bundle: .main,
            )
        }
    }

    private static func stageValue(_ stage: VoiceInputProcessingStage) -> String {
        switch stage {
        case .recordingLimitReached:
            String(localized: "Maximale Aufnahmedauer erreicht; Transkript wird abgeschlossen", bundle: .main)
        case .finalizingLiveTranscript:
            String(localized: "Live-Transkript wird abgeschlossen", bundle: .main)
        case .preparingPrecisionModel:
            String(localized: "Lokales Präzisionsmodell wird vorbereitet", bundle: .main)
        case .preciseLocalTranscription:
            String(localized: "Präzise lokale Transkription läuft", bundle: .main)
        case .appleSpeechFallback:
            String(localized: "Apple Speech wird als Fallback verwendet", bundle: .main)
        }
    }
}
