@preconcurrency import AVFoundation
import Foundation

extension AppleVoiceInputService {
    func scheduleProcessingDeadline() {
        processingDeadlineTask?.cancel()
        processingDeadlineTask = Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            await self?.finishProcessingAfterDeadline()
        }
    }

    func scheduleRecordingDeadline() {
        recordingDeadlineTask?.cancel()
        recordingDeadlineTask = nil
        guard let maximumRecordingDuration else { return }
        recordingDeadlineTask = Task.detached { [weak self] in
            do {
                try await Task.sleep(for: maximumRecordingDuration)
            } catch {
                return
            }
            await self?.finishRecordingAtLimit()
        }
    }

    func finishRecordingAtLimit() {
        guard isActive, !isStopping else { return }
        stop(processingStage: .recordingLimitReached)
    }

    func resetRuntimeState() {
        isActive = false
        isStopping = false
        stopAudioCapture()
        inputContinuation?.finish()
        inputConverter = nil
        precisionAccumulator?.discard()
        precisionAccumulator = nil
        precisionCaptureTask?.cancel()
        precisionCaptureTask = nil
        precisionCaptureFailed = false
        lexiconTask?.cancel()
        lexiconTask = nil
        recognitionContext = .localDefault
        activeLocaleIdentifier = nil
        startupFailure = nil
        inputContinuation = nil
        analysisTask?.cancel()
        analysisTask = nil
        resultsTask?.cancel()
        resultsTask = nil
        completionTask?.cancel()
        completionTask = nil
        processingDeadlineTask?.cancel()
        processingDeadlineTask = nil
        recordingDeadlineTask?.cancel()
        recordingDeadlineTask = nil
        analyzer = nil
        resetTranscript()
    }

    func resetTranscript() {
        transcriptAssembler.reset()
    }

    func reportInputLevel(_ level: Double) {
        guard isActive else { return }
        continuation.yield(.inputLevel(level))
    }

    var activeInputDeviceName: String {
        AVCaptureDevice.default(for: .audio)?.localizedName ?? "Standard-Audioeingang"
    }

    func stopAudioCapture() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }
}
