import Foundation

public enum VoiceInputEvent: Equatable, Sendable {
    case started(VoiceInputSessionContext)
    case inputLevel(Double)
    case partial(String)
    case processing(VoiceInputProcessingStage)
    case finalized(VoiceInputResult)
    case failed(VoiceInputFailure)
    case cancelled
}

public enum VoiceInputProcessingStage: Equatable, Sendable {
    case recordingLimitReached
    case finalizingLiveTranscript
    case preparingPrecisionModel
    case preciseLocalTranscription
    case appleSpeechFallback
}

public enum VoiceInputRecognitionEngine: Equatable, Sendable {
    case appleSpeech
    case localWhisper
    /// Streamed to a speech-to-text service (Soniox) while speaking.
    case cloudStreaming
}

public struct VoiceInputResult: Equatable, Sendable {
    public let transcript: String
    public let engine: VoiceInputRecognitionEngine
    public let fallbackMessage: String?

    public init(
        transcript: String,
        engine: VoiceInputRecognitionEngine,
        fallbackMessage: String? = nil,
    ) {
        self.transcript = transcript
        self.engine = engine
        self.fallbackMessage = fallbackMessage
    }
}

public struct VoiceInputSessionContext: Equatable, Sendable {
    public let requestedLocaleIdentifier: String
    public let effectiveLocaleIdentifier: String
    public let inputDeviceName: String
    public let preciseLocalTranscriptionEnabled: Bool

    public init(
        requestedLocaleIdentifier: String,
        effectiveLocaleIdentifier: String,
        inputDeviceName: String,
        preciseLocalTranscriptionEnabled: Bool = false,
    ) {
        self.requestedLocaleIdentifier = requestedLocaleIdentifier
        self.effectiveLocaleIdentifier = effectiveLocaleIdentifier
        self.inputDeviceName = inputDeviceName
        self.preciseLocalTranscriptionEnabled = preciseLocalTranscriptionEnabled
    }
}

public enum VoiceInputFailure: Equatable, Sendable {
    case microphoneDenied
    case onDeviceRecognitionUnavailable
    case recognizerUnavailable
    case audioInputUnavailable
    case recordingLimitReached
    case recognitionFailed

    public var message: String {
        switch self {
        case .microphoneDenied:
            String(localized: "Der Mikrofonzugriff wurde nicht erlaubt.", bundle: .main)
        case .onDeviceRecognitionUnavailable:
            String(
                localized:
                "Für die gewählte Sprache ist keine lokale Spracherkennung verfügbar. Wähle eine andere Sprache.",
                bundle: .main,
            )
        case .recognizerUnavailable:
            String(localized: "Die lokale Spracherkennung ist momentan nicht verfügbar.", bundle: .main)
        case .audioInputUnavailable:
            String(localized: "Es ist kein verwendbarer Audioeingang verfügbar.", bundle: .main)
        case .recordingLimitReached:
            String(
                localized: "Die maximale Aufnahmedauer von 60 Sekunden wurde erreicht; das Diktat wird abgeschlossen.",
                bundle: .main,
            )
        case .recognitionFailed:
            String(localized: "Das Diktat konnte nicht transkribiert werden.", bundle: .main)
        }
    }
}
