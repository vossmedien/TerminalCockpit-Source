@preconcurrency import AVFoundation
import CoreMedia
import Foundation
@preconcurrency import Speech
import VoiceInputFeature

@MainActor
public final class AppleVoiceInputService: VoiceInputService {
    /// Dictation runs until the user stops it; tests may still set a limit.
    static let defaultMaximumRecordingDuration: Duration? = nil
    static let defaultPrecisionTranscriptionTimeout: Duration = .seconds(45)

    public let events: AsyncStream<VoiceInputEvent>

    let continuation: AsyncStream<VoiceInputEvent>.Continuation
    let precisionTranscriber: (any LocalVoiceTranscribing)?
    let maximumRecordingDuration: Duration?
    let precisionTranscriptionTimeout: Duration
    let audioEngine = AVAudioEngine()
    var analyzer: SpeechAnalyzer?
    var inputConverter: SpeechAudioBufferConverter?
    var precisionAccumulator: WhisperAudioBufferAccumulator?
    var precisionCaptureTask: Task<[Float]?, Never>?
    var recognitionContext = VoiceInputRecognitionContext.localDefault
    var activeLocaleIdentifier: String?
    var lexiconTask: Task<[String], Never>?
    var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    var analysisTask: Task<CMTime?, Error>?
    var resultsTask: Task<Void, Never>?
    var completionTask: Task<Void, Never>?
    var processingDeadlineTask: Task<Void, Never>?
    var recordingDeadlineTask: Task<Void, Never>?
    var startupID: UUID?
    var startupFailure: VoiceInputFailure?
    var transcriptAssembler = ProgressiveVoiceTranscript()
    var isActive = false
    var isStopping = false
    var tapInstalled = false
    var precisionCaptureFailed = false

    public init() {
        precisionTranscriber = nil
        maximumRecordingDuration = Self.defaultMaximumRecordingDuration
        precisionTranscriptionTimeout = Self.defaultPrecisionTranscriptionTimeout
        let stream = AsyncStream.makeStream(
            of: VoiceInputEvent.self,
            bufferingPolicy: .bufferingNewest(8),
        )
        events = stream.stream
        continuation = stream.continuation
    }

    public init(
        precisionModelDirectory: URL,
        precisionModelIdentifier: String = "large-v3-v20240930_626MB",
    ) {
        precisionTranscriber = WhisperKitVoiceTranscriber(
            modelDirectory: precisionModelDirectory,
            modelIdentifier: precisionModelIdentifier,
        )
        maximumRecordingDuration = Self.defaultMaximumRecordingDuration
        precisionTranscriptionTimeout = Self.defaultPrecisionTranscriptionTimeout
        let stream = AsyncStream.makeStream(
            of: VoiceInputEvent.self,
            bufferingPolicy: .bufferingNewest(8),
        )
        events = stream.stream
        continuation = stream.continuation
    }

    init(
        precisionTranscriber: (any LocalVoiceTranscribing)?,
        maximumRecordingDuration: Duration? = AppleVoiceInputService.defaultMaximumRecordingDuration,
        precisionTranscriptionTimeout: Duration = AppleVoiceInputService.defaultPrecisionTranscriptionTimeout,
    ) {
        self.precisionTranscriber = precisionTranscriber
        self.maximumRecordingDuration = maximumRecordingDuration
        self.precisionTranscriptionTimeout = precisionTranscriptionTimeout
        let stream = AsyncStream.makeStream(
            of: VoiceInputEvent.self,
            bufferingPolicy: .bufferingNewest(8),
        )
        events = stream.stream
        continuation = stream.continuation
    }

    public func supportedLocaleIdentifiers() async -> [String] {
        guard SpeechTranscriber.isAvailable else { return [] }
        return await SpeechTranscriber.supportedLocales
            .map(\.identifier)
            .sorted()
    }

    public func stop() {
        stop(processingStage: .finalizingLiveTranscript)
    }

    func stop(processingStage: VoiceInputProcessingStage) {
        guard isActive, !isStopping, let analyzer else { return }
        isStopping = true
        recordingDeadlineTask?.cancel()
        recordingDeadlineTask = nil
        stopAudioCapture()
        finishPrecisionCapture()
        continuation.yield(.processing(processingStage))
        do {
            for input in try inputConverter?.flush() ?? [] {
                inputContinuation?.yield(input)
            }
        } catch {
            complete(.failed(.audioInputUnavailable))
            return
        }
        inputContinuation?.finish()
        let analysisTask = analysisTask
        let resultsTask = resultsTask
        scheduleProcessingDeadline()
        finalizeRecognition(
            analyzer: analyzer,
            analysisTask: analysisTask,
            resultsTask: resultsTask,
        )
    }

    public func cancel() {
        let hadPendingStartup = startupID != nil
        startupID = nil
        let activeAnalyzer = analyzer
        guard isActive else {
            resetRuntimeState()
            if hadPendingStartup {
                continuation.yield(.cancelled)
            }
            if let activeAnalyzer {
                Task.detached {
                    await activeAnalyzer.cancelAndFinishNow()
                }
            }
            return
        }
        isStopping = true
        stopAudioCapture()
        inputContinuation?.finish()
        analysisTask?.cancel()
        resultsTask?.cancel()
        completionTask?.cancel()
        lexiconTask?.cancel()
        precisionAccumulator?.discard()
        complete(.cancelled)
        if let activeAnalyzer {
            Task.detached {
                await activeAnalyzer.cancelAndFinishNow()
            }
        }
    }

    var usesPreciseLocalTranscription: Bool {
        recognitionContext.prefersPreciseLocalTranscription && precisionTranscriber != nil
    }
}

#if DEBUG
    public extension AppleVoiceInputService {
        static func debugSuspendedPrecisionFixture() -> AppleVoiceInputService {
            AppleVoiceInputService(
                precisionTranscriber: DebugSuspendedLocalVoiceTranscriber(),
            )
        }
    }

    private actor DebugSuspendedLocalVoiceTranscriber: LocalVoiceTranscribing {
        func transcribe(_: LocalVoiceTranscriptionRequest) async throws -> String {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                    continuation.resume(returning: "Verspätetes Fixture-Ergebnis")
                }
            }
        }
    }
#endif
