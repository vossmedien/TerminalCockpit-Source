import Foundation
import VoiceInputFeature

/// Dictation through Soniox when an API key is stored, otherwise (or when Soniox cannot be
/// reached) through Apple's speech recognition with the local Whisper pass.
@MainActor
public final class RoutingVoiceInputService: VoiceInputService {
    public let events: AsyncStream<VoiceInputEvent>
    private let continuation: AsyncStream<VoiceInputEvent>.Continuation
    private let cloud: SonioxVoiceInputService
    private let local: any VoiceInputService
    private var active: (any VoiceInputService)?
    private var forwarders: [Task<Void, Never>] = []

    public init(cloud: SonioxVoiceInputService, local: any VoiceInputService) {
        self.cloud = cloud
        self.local = local
        (events, continuation) = AsyncStream<VoiceInputEvent>.makeStream()
        forwarders = [forward(cloud.events), forward(local.events)]
    }

    public var cloudCredentials: (any VoiceCloudCredentialStoring)? {
        cloud.cloudCredentials
    }

    public func supportedLocaleIdentifiers() async -> [String] {
        await local.supportedLocaleIdentifiers()
    }

    public func start(localeIdentifier: String, recognitionContext: VoiceInputRecognitionContext) async throws {
        if cloud.isConfigured {
            do {
                active = cloud
                try await cloud.start(localeIdentifier: localeIdentifier, recognitionContext: recognitionContext)
                return
            } catch let error as VoiceInputServiceError where error.failure == .microphoneDenied {
                active = nil
                throw error
            } catch {
                // Soniox unreachable: dictate locally instead of failing.
            }
        }
        active = local
        try await local.start(localeIdentifier: localeIdentifier, recognitionContext: recognitionContext)
    }

    public func stop() {
        active?.stop()
    }

    public func cancel() {
        active?.cancel()
    }

    private func forward(_ stream: AsyncStream<VoiceInputEvent>) -> Task<Void, Never> {
        let continuation = continuation
        return Task {
            for await event in stream {
                continuation.yield(event)
            }
        }
    }
}
