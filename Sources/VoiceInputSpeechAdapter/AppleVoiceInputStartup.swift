import Foundation
@preconcurrency import Speech
import VoiceInputFeature

extension AppleVoiceInputService {
    public func start(
        localeIdentifier: String,
        recognitionContext: VoiceInputRecognitionContext,
    ) async throws {
        let startupID = try beginStartup(
            localeIdentifier: localeIdentifier,
            recognitionContext: recognitionContext,
        )
        do {
            try await authorize()
            try requireCurrentStartup(startupID)
            let prepared = try await prepareTranscriber(
                localeIdentifier: localeIdentifier,
                startupID: startupID,
            )
            try await prepareAssets(for: prepared.transcriber, startupID: startupID)
            try await beginRecognition(
                using: prepared.transcriber,
                requestedLocaleIdentifier: localeIdentifier,
                effectiveLocaleIdentifier: prepared.localeIdentifier,
                startupID: startupID,
            )
            try requireCurrentStartup(startupID)
            self.startupID = nil
        } catch {
            throw finishStartup(error, startupID: startupID)
        }
    }

    func requireCurrentStartup(_ id: UUID) throws {
        if let startupFailure {
            throw VoiceInputServiceError(startupFailure)
        }
        guard startupID == id else { throw CancellationError() }
    }
}

private extension AppleVoiceInputService {
    func beginStartup(
        localeIdentifier: String,
        recognitionContext: VoiceInputRecognitionContext,
    ) throws -> UUID {
        guard !isActive, startupID == nil else {
            throw VoiceInputServiceError(.recognitionFailed)
        }
        let id = UUID()
        startupID = id
        startupFailure = nil
        self.recognitionContext = recognitionContext
        activeLocaleIdentifier = localeIdentifier
        return id
    }

    func prepareTranscriber(
        localeIdentifier: String,
        startupID: UUID,
    ) async throws -> (transcriber: SpeechTranscriber, localeIdentifier: String) {
        let requestedLocale = Locale(identifier: localeIdentifier)
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
        else {
            throw VoiceInputServiceError(.onDeviceRecognitionUnavailable)
        }
        try requireCurrentStartup(startupID)
        guard VoiceRecognitionLocalePolicy.resolve(
            explicitIdentifier: localeIdentifier,
            preferredLanguages: [],
            supportedIdentifiers: [locale.identifier],
        ) != nil
        else {
            throw VoiceInputServiceError(.onDeviceRecognitionUnavailable)
        }
        return (
            SpeechTranscriber(locale: locale, preset: .progressiveTranscription),
            locale.identifier,
        )
    }

    func prepareAssets(
        for transcriber: SpeechTranscriber,
        startupID: UUID,
    ) async throws {
        let status = await AssetInventory.status(forModules: [transcriber])
        try requireCurrentStartup(startupID)
        switch status {
        case .installed:
            return
        case .supported, .downloading:
            try await installAssets(for: transcriber, startupID: startupID)
        case .unsupported:
            throw VoiceInputServiceError(.onDeviceRecognitionUnavailable)
        @unknown default:
            throw VoiceInputServiceError(.onDeviceRecognitionUnavailable)
        }
    }

    func installAssets(
        for transcriber: SpeechTranscriber,
        startupID: UUID,
    ) async throws {
        guard let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
            return
        }
        try await installation.downloadAndInstall()
        try requireCurrentStartup(startupID)
    }

    func finishStartup(_ error: Error, startupID: UUID) -> Error {
        guard self.startupID == startupID else { return CancellationError() }
        self.startupID = nil
        let startupFailure = startupFailure
        resetRuntimeState()
        if let startupFailure {
            return VoiceInputServiceError(startupFailure)
        }
        if error is CancellationError {
            return CancellationError()
        }
        if let serviceError = error as? VoiceInputServiceError {
            return serviceError
        }
        return VoiceInputServiceError(.recognizerUnavailable)
    }
}
