import Foundation
import VoiceInputFeature
@preconcurrency import WhisperKit

actor WhisperKitVoiceTranscriber: LocalVoiceTranscribing {
    static let defaultModelIdentifier = "large-v3-v20240930_626MB"
    static let defaultIdleEvictionDelay: Duration = .seconds(120)

    private let modelDirectory: URL
    private let modelIdentifier: String
    private let idleEvictionDelay: Duration
    private var pipeline: WhisperKit?
    private var activeTranscriptions = 0
    private var evictionGeneration = 0
    private var evictionTask: Task<Void, Never>?

    init(
        modelDirectory: URL,
        modelIdentifier: String = defaultModelIdentifier,
        idleEvictionDelay: Duration = defaultIdleEvictionDelay,
    ) {
        self.modelDirectory = modelDirectory
        self.modelIdentifier = modelIdentifier
        self.idleEvictionDelay = idleEvictionDelay
    }

    func transcribe(_ request: LocalVoiceTranscriptionRequest) async throws -> String {
        beginPipelineUse()
        defer { endPipelineUse() }
        guard request.samples.count >= WhisperKit.sampleRate / 4 else {
            throw LocalVoiceTranscriptionError.insufficientAudio
        }
        try Task.checkCancellation()
        let pipeline = try await loadedPipeline()
        let options = DecodingOptions(
            language: Self.languageCode(from: request.localeIdentifier),
            temperatureFallbackCount: 2,
            chunkingStrategy: .vad,
        )
        let results = try await pipeline.transcribe(
            audioArray: request.samples,
            decodeOptions: options,
        )
        try Task.checkCancellation()
        let rawTranscript = results.map(\.text).joined(separator: " ")
        let corrected = VoiceVocabularyCorrector.correct(
            VoiceTranscript.normalized(rawTranscript),
            vocabulary: request.vocabulary,
        )
        guard !corrected.isEmpty else {
            throw LocalVoiceTranscriptionError.emptyTranscript
        }
        return corrected
    }

    private func loadedPipeline() async throws -> WhisperKit {
        if let pipeline {
            return pipeline
        }
        try FileManager.default.createDirectory(
            at: modelDirectory,
            withIntermediateDirectories: true,
        )
        let modelFolder: URL = if let cachedModelFolder = WhisperKitModelCache.cachedModelFolder(
            in: modelDirectory,
            modelIdentifier: modelIdentifier,
        ) {
            cachedModelFolder
        } else {
            try await WhisperKit.download(
                variant: modelIdentifier,
                downloadBase: modelDirectory,
                from: WhisperKitModelCache.repository,
            )
        }
        try WhisperKitModelCache.validateModel(at: modelFolder)
        let config = WhisperKitConfig(
            downloadBase: modelDirectory,
            modelRepo: WhisperKitModelCache.repository,
            modelFolder: modelFolder.path,
            tokenizerFolder: modelDirectory,
            verbose: false,
            prewarm: true,
            load: true,
            download: false,
        )
        let pipeline = try await WhisperKit(config)
        try WhisperKitModelCache.validateTokenizer(in: modelDirectory)
        self.pipeline = pipeline
        return pipeline
    }

    private func beginPipelineUse() {
        activeTranscriptions += 1
        evictionGeneration += 1
        evictionTask?.cancel()
        evictionTask = nil
    }

    private func endPipelineUse() {
        activeTranscriptions = max(0, activeTranscriptions - 1)
        guard activeTranscriptions == 0 else { return }
        let generation = evictionGeneration
        let delay = idleEvictionDelay
        evictionTask?.cancel()
        evictionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.evictPipelineIfIdle(generation: generation)
        }
    }

    private func evictPipelineIfIdle(generation: Int) async {
        guard activeTranscriptions == 0,
              generation == evictionGeneration,
              let pipeline
        else { return }
        self.pipeline = nil
        evictionTask = nil
        await pipeline.unloadModels()
    }

    private static func languageCode(from localeIdentifier: String) -> String {
        localeIdentifier
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map(String.init)?
            .lowercased() ?? "de"
    }
}
