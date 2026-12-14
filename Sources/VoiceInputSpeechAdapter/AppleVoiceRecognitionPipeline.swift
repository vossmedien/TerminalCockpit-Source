@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech
import VoiceInputFeature

extension AppleVoiceInputService {
    func finalizeRecognition(
        analyzer: SpeechAnalyzer,
        analysisTask: Task<CMTime?, Error>?,
        resultsTask: Task<Void, Never>?,
    ) {
        completionTask = Task { [weak self] in
            do {
                if let finalSampleTime = try await analysisTask?.value {
                    try await analyzer.finalizeAndFinish(through: finalSampleTime)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                let resultDrainWatchdog = Task {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled, self?.analyzer === analyzer else { return }
                    resultsTask?.cancel()
                }
                await resultsTask?.value
                resultDrainWatchdog.cancel()
                await self?.finishCompletedRecognition()
            } catch {
                self?.finishFailedRecognition()
            }
        }
    }

    func beginRecognition(
        using transcriber: SpeechTranscriber,
        requestedLocaleIdentifier: String,
        effectiveLocaleIdentifier: String,
        startupID: UUID,
    ) async throws {
        let inputNode = audioEngine.inputNode
        let naturalFormat = inputNode.outputFormat(forBus: 0)
        let analyzerFormat = try await analyzerFormat(
            for: transcriber,
            inputFormat: naturalFormat,
            startupID: startupID,
        )

        let converter = try SpeechAudioBufferConverter(
            inputFormat: naturalFormat,
            outputFormat: analyzerFormat,
        )
        let inputStream = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        resetTranscript()
        self.analyzer = analyzer
        inputConverter = converter
        configurePrecisionCapture(inputFormat: naturalFormat)
        inputContinuation = inputStream.continuation
        monitorResults(from: transcriber, startupID: startupID, analyzer: analyzer)

        try await analyzer.prepareToAnalyze(in: analyzerFormat)
        try requireCurrentStartup(startupID)
        preparePrecisionLexicon()
        isActive = true
        analysisTask = Task {
            try await analyzer.analyzeSequence(inputStream.stream)
        }
        installAudioTap(
            on: inputNode,
            format: naturalFormat,
            converter: converter,
            continuation: inputStream.continuation,
        )
        try await startAudioEngine(analyzer: analyzer)
        try requireCurrentStartup(startupID)
        scheduleRecordingDeadline()
        publishStartedContext(
            requestedLocaleIdentifier: requestedLocaleIdentifier,
            effectiveLocaleIdentifier: effectiveLocaleIdentifier,
        )
    }

    func analyzerFormat(
        for transcriber: SpeechTranscriber,
        inputFormat: AVAudioFormat,
        startupID: UUID,
    ) async throws -> AVAudioFormat {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                  compatibleWith: [transcriber],
                  considering: inputFormat,
              )
        else {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        try requireCurrentStartup(startupID)
        return format
    }

    func preparePrecisionLexicon() {
        guard usesPreciseLocalTranscription else { return }
        let recognitionContext = recognitionContext
        lexiconTask = Task {
            await ProjectVoiceLexiconBuilder.terms(for: recognitionContext)
        }
    }

    func configurePrecisionCapture(inputFormat: AVAudioFormat) {
        guard usesPreciseLocalTranscription else { return }
        do {
            precisionAccumulator = try WhisperAudioBufferAccumulator(inputFormat: inputFormat)
        } catch {
            precisionCaptureFailed = true
        }
    }

    func publishStartedContext(
        requestedLocaleIdentifier: String,
        effectiveLocaleIdentifier: String,
    ) {
        continuation.yield(.started(VoiceInputSessionContext(
            requestedLocaleIdentifier: requestedLocaleIdentifier,
            effectiveLocaleIdentifier: effectiveLocaleIdentifier,
            inputDeviceName: activeInputDeviceName,
            preciseLocalTranscriptionEnabled: usesPreciseLocalTranscription,
        )))
    }

    func installAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        converter: SpeechAudioBufferConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
    ) {
        let callback = AudioTapCallbackBridge(
            converter: converter,
            continuation: continuation,
            failureRelay: AudioTapFailureRelay(service: self),
            precisionAccumulator: precisionAccumulator,
            precisionFailureRelay: PrecisionCaptureFailureRelay(service: self),
            levelRelay: AudioInputLevelRelay(service: self),
        )
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: callback.callback())
        tapInstalled = true
    }

    func startAudioEngine(analyzer: SpeechAnalyzer) async throws {
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            await analyzer.cancelAndFinishNow()
            resetRuntimeState()
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
    }

    func monitorResults(
        from transcriber: SpeechTranscriber,
        startupID: UUID,
        analyzer: SpeechAnalyzer,
    ) {
        resultsTask?.cancel()
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled else { return }
                    self?.receive(result)
                }
                guard !Task.isCancelled else { return }
                await self?.finishUnexpectedResultsStream(startupID: startupID, analyzer: analyzer)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self?.analyzer === analyzer else { return }
                if self?.isActive == true {
                    self?.complete(.failed(.recognitionFailed))
                } else {
                    await self?.finishUnexpectedResultsStream(startupID: startupID, analyzer: analyzer)
                }
            }
        }
    }

    /// Speech may end its progressive-results stream independently of the microphone.  A
    /// recording indicator must never remain active after that happens, because no later words
    /// could reach the transcript.
    func finishUnexpectedResultsStream(startupID: UUID, analyzer: SpeechAnalyzer) async {
        guard self.analyzer === analyzer else { return }
        guard isActive else {
            guard self.startupID == startupID else { return }
            startupFailure = .recognitionFailed
            await analyzer.cancelAndFinishNow()
            return
        }
        guard !isStopping else { return }
        await failActiveRecognition(.recognitionFailed)
    }

    func receive(_ result: SpeechTranscriber.Result) {
        guard isActive else { return }
        let startSeconds = result.range.start.seconds
        let endSeconds = result.range.end.seconds
        transcriptAssembler.ingest(VoiceTranscriptSegment(
            text: String(result.text.characters),
            startSeconds: startSeconds.isFinite ? startSeconds : 0,
            endSeconds: endSeconds.isFinite ? endSeconds : startSeconds,
            isFinal: result.isFinal,
        ))
        continuation.yield(.partial(currentTranscript))
    }

    func finishFailedRecognition() {
        processingDeadlineTask?.cancel()
        complete(.failed(.recognitionFailed))
    }

    var currentTranscript: String {
        transcriptAssembler.text
    }

    func complete(_ event: VoiceInputEvent) {
        guard isActive else { return }
        resetRuntimeState()
        continuation.yield(event)
    }

    func finishProcessingAfterDeadline() {
        guard isActive, isStopping else { return }
        let activeAnalyzer = analyzer
        complete(.failed(.recognitionFailed))
        if let activeAnalyzer {
            Task.detached {
                await activeAnalyzer.cancelAndFinishNow()
            }
        }
    }

    func failActiveRecognition(_ failure: VoiceInputFailure) async {
        guard isActive else { return }
        let activeAnalyzer = analyzer
        stopAudioCapture()
        inputContinuation?.finish()
        resultsTask?.cancel()
        complete(.failed(failure))
        if let activeAnalyzer {
            Task.detached {
                await activeAnalyzer.cancelAndFinishNow()
            }
        }
    }
}
