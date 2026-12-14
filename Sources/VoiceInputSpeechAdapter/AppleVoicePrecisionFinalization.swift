import Foundation
import VoiceInputFeature

extension AppleVoiceInputService {
    func finishCompletedRecognition() async {
        processingDeadlineTask?.cancel()
        let appleTranscript = currentTranscript
        guard usesPreciseLocalTranscription else {
            finishWithAppleTranscript(appleTranscript)
            return
        }
        guard let precisionRequest = await makePrecisionRequest() else {
            finishWithAppleFallback(
                appleTranscript,
                reason: String(
                    localized: "Präzise lokale Erkennung war nicht verfügbar; Apple Speech wurde verwendet.",
                    bundle: .main,
                ),
            )
            return
        }
        await finishPrecisionRecognition(
            request: precisionRequest,
            appleTranscript: appleTranscript,
        )
    }

    func finishPrecisionCapture() {
        guard !precisionCaptureFailed, let precisionAccumulator else { return }
        self.precisionAccumulator = nil
        precisionCaptureTask = Task.detached(priority: .userInitiated) {
            try? precisionAccumulator.finish()
        }
    }

    private func makePrecisionRequest() async -> LocalVoiceTranscriptionRequest? {
        guard !precisionCaptureFailed,
              precisionTranscriber != nil,
              let precisionSamples = await precisionCaptureTask?.value,
              !precisionSamples.isEmpty
        else {
            return nil
        }
        return LocalVoiceTranscriptionRequest(
            samples: precisionSamples,
            localeIdentifier: activeLocaleIdentifier ?? Locale.current.identifier,
            vocabulary: recognitionContext.customTerms,
        )
    }

    private func finishPrecisionRecognition(
        request: LocalVoiceTranscriptionRequest,
        appleTranscript: String,
    ) async {
        guard let precisionTranscriber else { return }
        continuation.yield(.processing(.preparingPrecisionModel))
        let vocabulary = await lexiconTask?.value ?? request.vocabulary
        guard !Task.isCancelled else { return }
        continuation.yield(.processing(.preciseLocalTranscription))
        let outcome = await boundedPrecisionTranscription(
            transcriber: precisionTranscriber,
            request: LocalVoiceTranscriptionRequest(
                samples: request.samples,
                localeIdentifier: request.localeIdentifier,
                vocabulary: vocabulary,
            ),
        )
        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success(transcript):
            complete(.finalized(VoiceInputResult(
                transcript: transcript,
                engine: .localWhisper,
            )))
        case .cancelled, .failed:
            finishWithAppleFallback(
                appleTranscript,
                reason: String(
                    localized:
                    "Das lokale Präzisionsmodell konnte nicht verwendet werden; Apple Speech wurde verwendet.",
                    bundle: .main,
                ),
            )
        case .timedOut:
            finishWithAppleFallback(
                appleTranscript,
                reason: String(
                    localized:
                    "Die präzise lokale Transkription dauerte zu lange; Apple Speech wurde verwendet.",
                    bundle: .main,
                ),
            )
        }
    }

    private func boundedPrecisionTranscription(
        transcriber: any LocalVoiceTranscribing,
        request: LocalVoiceTranscriptionRequest,
    ) async -> PrecisionTranscriptionOutcome {
        let race = PrecisionTranscriptionRace()
        let transcriptionTask = Task.detached(priority: .userInitiated) {
            do {
                let transcript = try await transcriber.transcribe(request)
                await race.resolve(.success(transcript))
            } catch is CancellationError {
                await race.resolve(.cancelled)
            } catch {
                await race.resolve(.failed)
            }
        }
        // Long dictations need longer to transcribe; up to a minute of audio the default holds.
        let audioSeconds = Double(request.samples.count) / WhisperAudioBufferAccumulator.sampleRate
        let timeout = max(precisionTranscriptionTimeout, .seconds(audioSeconds * 0.75))
        let timeoutTask = Task.detached {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await race.resolve(.timedOut)
        }
        let outcome = await withTaskCancellationHandler {
            await race.wait()
        } onCancel: {
            transcriptionTask.cancel()
            timeoutTask.cancel()
            Task { await race.resolve(.cancelled) }
        }
        transcriptionTask.cancel()
        timeoutTask.cancel()
        return outcome
    }

    private func finishWithAppleTranscript(_ transcript: String) {
        if transcript.isEmpty {
            complete(.failed(.recognitionFailed))
        } else {
            complete(.finalized(VoiceInputResult(
                transcript: transcript,
                engine: .appleSpeech,
            )))
        }
    }

    private func finishWithAppleFallback(_ transcript: String, reason: String) {
        continuation.yield(.processing(.appleSpeechFallback))
        if transcript.isEmpty {
            complete(.failed(.recognitionFailed))
        } else {
            complete(.finalized(VoiceInputResult(
                transcript: transcript,
                engine: .appleSpeech,
                fallbackMessage: reason,
            )))
        }
    }
}

private enum PrecisionTranscriptionOutcome: Sendable {
    case success(String)
    case failed
    case timedOut
    case cancelled
}

private actor PrecisionTranscriptionRace {
    private var outcome: PrecisionTranscriptionOutcome?
    private var continuation: CheckedContinuation<PrecisionTranscriptionOutcome, Never>?

    func wait() async -> PrecisionTranscriptionOutcome {
        if let outcome {
            return outcome
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func resolve(_ proposedOutcome: PrecisionTranscriptionOutcome) {
        guard outcome == nil else { return }
        outcome = proposedOutcome
        continuation?.resume(returning: proposedOutcome)
        continuation = nil
    }
}
