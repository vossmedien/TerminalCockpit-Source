@preconcurrency import AVFoundation
import Foundation
import Speech

/// On-device speech to text with `SpeechAnalyzer`. Publishes the running transcript and the input
/// level (for the orb). Audio is never stored.
@MainActor
final class LiveTranscriber {
    var onTranscript: (String) -> Void = { _ in }
    var onLevel: (Float) -> Void = { _ in }
    var onFailure: (String) -> Void = { _ in }

    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Error>?
    private var finalized = ""
    private var volatile = ""
    private var isFinishing = false
    private var finishing: Task<String, Never>?

    var transcript: String {
        (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func start(locale: Locale = Locale(identifier: "de-DE")) async throws {
        isFinishing = false
        finishing = nil
        do {
            try await startRecognition(locale: locale)
        } catch {
            await abandonStart()
            throw error
        }
    }

    private func startRecognition(locale: Locale) async throws {
        guard SpeechTranscriber.isAvailable,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        else { throw TranscriberError.unavailable }
        try checkNotFinishing()
        guard await AVAudioApplication.requestRecordPermission() else { throw TranscriberError.microphoneDenied }
        try checkNotFinishing()
        let transcriber = SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
        if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await installation.downloadAndInstall()
        }
        try checkNotFinishing()
        try Self.activateAudioSession()

        let input = engine.inputNode
        let natural = input.outputFormat(forBus: 0)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: natural,
        ) else { throw TranscriberError.unavailable }
        try checkNotFinishing()
        guard let converter = AVAudioConverter(from: natural, to: format) else {
            throw TranscriberError.unavailable
        }

        finalized = ""
        volatile = ""
        let stream = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        continuation = stream.continuation
        monitorResults(from: transcriber)
        try await analyzer.prepareToAnalyze(in: format)
        try checkNotFinishing()
        analysisTask = Task { _ = try await analyzer.analyzeSequence(stream.stream) }
        try installAudioTap(
            input: input,
            natural: natural,
            converter: converter,
            format: format,
            continuation: stream.continuation,
        )
    }

    private func installAudioTap(
        input: AVAudioInputNode, natural: AVAudioFormat, converter: AVAudioConverter,
        format: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation,
    ) throws {
        let tap = TapBridge(
            converter: converter,
            output: format,
            continuation: continuation,
        ) { [weak self] level in
            Task { @MainActor in self?.onLevel(level) }
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: natural, block: tap.block())
        try checkNotFinishing()
        engine.prepare()
        try engine.start()
    }

    private static func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
    }

    private func checkNotFinishing() throws {
        guard !isFinishing else { throw CancellationError() }
    }

    private func abandonStart() async {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
        resultsTask?.cancel()
        resultsTask = nil
        analysisTask?.cancel()
        analysisTask = nil
        let analyzer = analyzer
        self.analyzer = nil
        await analyzer?.cancelAndFinishNow()
    }

    /// Stops listening and waits for the final text. Stop and Send can overlap: both get the same end.
    func finish() async -> String {
        if let finishing {
            return await finishing.value
        }
        let task = Task { await endSession() }
        finishing = task
        return await task.value
    }

    private func endSession() async -> String {
        isFinishing = true
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await lastResults()
        analysisTask?.cancel()
        analyzer = nil
        return transcript
    }

    /// The final words can still be on their way when the analyzer is done; a stream that never ends
    /// must not hold up sending.
    private func lastResults() async {
        guard let results = resultsTask else { return }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(1))
            results.cancel()
        }
        await results.value
        deadline.cancel()
    }

    func cancel() async {
        isFinishing = true
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
        analysisTask?.cancel()
        analyzer = nil
    }

    private func receive(_ text: String, isFinal: Bool) {
        if isFinal {
            finalized += text
            volatile = ""
        } else {
            volatile = text
        }
        onTranscript(transcript)
    }

    private func monitorResults(from transcriber: SpeechTranscriber) {
        // Cancelled in `finish`/`cancel`, so the strong capture ends with the session.
        resultsTask = Task {
            do {
                for try await result in transcriber.results {
                    self.receive(String(result.text.characters), isFinal: result.isFinal)
                }
                finishUnexpectedResultsStream()
            } catch is CancellationError {
                return
            } catch {
                finishUnexpectedResultsStream()
            }
        }
    }

    private func finishUnexpectedResultsStream() {
        guard !isFinishing, analyzer != nil else { return }
        isFinishing = true
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
        analysisTask?.cancel()
        analysisTask = nil
        let analyzer = analyzer
        self.analyzer = nil
        Task { await analyzer?.cancelAndFinishNow() }
        onFailure("Die Spracherkennung wurde unterbrochen. Das Diktat wurde beendet.")
    }

    enum TranscriberError: LocalizedError {
        case unavailable, microphoneDenied

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "Spracherkennung auf diesem iPhone nicht verfügbar.")
            case .microphoneDenied: String(localized: "Mikrofonzugriff ist nicht erlaubt.")
            }
        }
    }
}

/// Runs on the audio thread: converts each buffer for the analyzer and reports the RMS level.
private final class TapBridge: @unchecked Sendable {
    let converter: AVAudioConverter
    let output: AVAudioFormat
    let continuation: AsyncStream<AnalyzerInput>.Continuation
    let level: @Sendable (Float) -> Void

    init(
        converter: AVAudioConverter,
        output: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        level: @escaping @Sendable (Float) -> Void,
    ) {
        self.converter = converter
        self.output = output
        self.continuation = continuation
        self.level = level
    }

    func block() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            level(Self.rms(buffer))
            let ratio = output.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, converted.frameLength > 0 {
                continuation.yield(AnalyzerInput(buffer: converted))
            }
        }
    }

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for index in 0 ..< Int(buffer.frameLength) {
            sum += data[index] * data[index]
        }
        return min(1, sqrt(sum / Float(buffer.frameLength)) * 8)
    }
}
