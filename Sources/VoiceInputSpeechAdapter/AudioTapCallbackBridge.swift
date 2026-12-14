@preconcurrency import AVFoundation
import Speech
import VoiceInputFeature

final class AudioTapCallbackBridge: @unchecked Sendable {
    private let converter: SpeechAudioBufferConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let failureRelay: AudioTapFailureRelay
    private let precisionAccumulator: WhisperAudioBufferAccumulator?
    private let precisionFailureRelay: PrecisionCaptureFailureRelay
    private let levelRelay: AudioInputLevelRelay
    private let levelMeter = AudioInputLevelMeter()

    init(
        converter: SpeechAudioBufferConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        failureRelay: AudioTapFailureRelay,
        precisionAccumulator: WhisperAudioBufferAccumulator?,
        precisionFailureRelay: PrecisionCaptureFailureRelay,
        levelRelay: AudioInputLevelRelay,
    ) {
        self.converter = converter
        self.continuation = continuation
        self.failureRelay = failureRelay
        self.precisionAccumulator = precisionAccumulator
        self.precisionFailureRelay = precisionFailureRelay
        self.levelRelay = levelRelay
    }

    func callback() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            do {
                if let level = levelMeter.measure(buffer) {
                    levelRelay.report(level)
                }
                do {
                    try precisionAccumulator?.append(buffer)
                } catch {
                    precisionFailureRelay.report(error)
                }
                for input in try converter.convert(buffer) {
                    continuation.yield(input)
                }
            } catch {
                failureRelay.reportAudioInputFailure()
            }
        }
    }
}

final class PrecisionCaptureFailureRelay: @unchecked Sendable {
    private weak var service: AppleVoiceInputService?

    init(service: AppleVoiceInputService) {
        self.service = service
    }

    func report(_ error: Error) {
        Task { @MainActor [weak service] in
            if let serviceError = error as? VoiceInputServiceError,
               serviceError.failure == .recordingLimitReached {
                service?.finishRecordingAtLimit()
                return
            }
            service?.precisionCaptureFailed = true
            service?.precisionAccumulator?.discard()
            service?.precisionAccumulator = nil
        }
    }
}

final class AudioInputLevelRelay: @unchecked Sendable {
    private weak var service: AppleVoiceInputService?

    init(service: AppleVoiceInputService) {
        self.service = service
    }

    func report(_ level: Double) {
        Task { @MainActor [weak service] in
            service?.reportInputLevel(level)
        }
    }
}

final class AudioTapFailureRelay: @unchecked Sendable {
    private weak var service: AppleVoiceInputService?

    init(service: AppleVoiceInputService) {
        self.service = service
    }

    func reportAudioInputFailure() {
        Task { @MainActor [weak service] in
            await service?.failActiveRecognition(.audioInputUnavailable)
        }
    }
}
