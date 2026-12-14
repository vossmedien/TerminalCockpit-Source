import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature
import VoiceInputFeature

@MainActor
@Observable
final class VoiceInputController {
    enum DeliveryAction: Equatable {
        case insert
        case send
    }

    enum Phase: Equatable {
        case idle
        case requestingPermission
        case recording
        case processing
        case preview
        case failed
    }

    let service: (any VoiceInputService)?

    private var eventTask: Task<Void, Never>?
    private var startRequestID: UUID?
    private(set) var deliveryAction = DeliveryAction.insert
    private(set) var phase = Phase.idle
    private(set) var target: VoiceInputTarget?
    private(set) var partialTranscript = ""
    private(set) var failureMessage: String?
    private(set) var supportedLocales: [VoiceRecognitionLocale] = []
    private(set) var selectedLocaleIdentifier: String?
    private(set) var requestedLocaleIdentifier: String?
    private(set) var effectiveLocaleIdentifier: String?
    private(set) var inputDeviceName: String?
    private(set) var inputLevel = 0.0
    private(set) var recordingStartedAt: Date?
    private(set) var processingStage = VoiceInputProcessingStage.finalizingLiveTranscript
    private(set) var preciseLocalTranscriptionEnabled = false
    private(set) var pendingDelivery: PendingDelivery?
    var previewTranscript = ""

    init(service: (any VoiceInputService)?) {
        self.service = service
        if let service {
            monitorEvents(from: service)
        }
    }

    var isAvailable: Bool {
        service != nil
    }

    var isCapturing: Bool {
        phase == .requestingPermission || phase == .recording || phase == .processing
    }

    func prepareLocaleSelection(
        explicitIdentifier: String?,
        preferredLanguages: [String] = Locale.preferredLanguages,
    ) async {
        guard let service else { return }
        let identifiers = await service.supportedLocaleIdentifiers()
        supportedLocales = VoiceRecognitionLocalePolicy.sortedLocales(identifiers)
        selectedLocaleIdentifier = VoiceRecognitionLocalePolicy.resolve(
            explicitIdentifier: explicitIdentifier,
            preferredLanguages: preferredLanguages,
            supportedIdentifiers: identifiers,
        )
    }

    func selectLocale(_ identifier: String) {
        guard supportedLocales.contains(where: { $0.id == identifier }) else { return }
        selectedLocaleIdentifier = identifier
    }

    func start(
        target: VoiceInputTarget,
        localeIdentifier: String? = nil,
        preferredLanguages: [String] = Locale.preferredLanguages,
        recognitionContext: VoiceInputRecognitionContext = .localDefault,
    ) async {
        guard let service, !isCapturing else { return }
        let requestID = beginStart(for: target)
        await prepareLocaleSelection(
            explicitIdentifier: localeIdentifier ?? selectedLocaleIdentifier,
            preferredLanguages: preferredLanguages,
        )
        guard startRequestID == requestID else { return }
        guard let selectedLocaleIdentifier else {
            startRequestID = nil
            fail(VoiceInputFailure.onDeviceRecognitionUnavailable.message)
            return
        }
        requestedLocaleIdentifier = selectedLocaleIdentifier
        await startService(
            service,
            localeIdentifier: selectedLocaleIdentifier,
            recognitionContext: recognitionContext,
            requestID: requestID,
        )
    }

    private func beginStart(for target: VoiceInputTarget) -> UUID {
        let requestID = UUID()
        startRequestID = requestID
        resetPresentation()
        self.target = target
        phase = .requestingPermission
        return requestID
    }

    private func startService(
        _ service: any VoiceInputService,
        localeIdentifier: String,
        recognitionContext: VoiceInputRecognitionContext,
        requestID: UUID,
    ) async {
        do {
            try await service.start(
                localeIdentifier: localeIdentifier,
                recognitionContext: recognitionContext,
            )
            finishSuccessfulStart(service, requestID: requestID)
        } catch {
            finishFailedStart(error, requestID: requestID)
        }
    }

    private func finishSuccessfulStart(
        _ service: any VoiceInputService,
        requestID: UUID,
    ) {
        guard startRequestID == requestID else {
            service.cancel()
            return
        }
        startRequestID = nil
        if phase == .requestingPermission {
            phase = .recording
        }
    }

    private func finishFailedStart(_ error: Error, requestID: UUID) {
        guard startRequestID == requestID else { return }
        startRequestID = nil
        if error is CancellationError {
            reset()
        } else if let serviceError = error as? VoiceInputServiceError {
            fail(serviceError.failure.message)
        } else {
            fail(VoiceInputFailure.recognitionFailed.message)
        }
    }

    func stop(deliveryAction: DeliveryAction = .insert) {
        guard phase == .recording else { return }
        self.deliveryAction = deliveryAction
        processingStage = .finalizingLiveTranscript
        phase = .processing
        service?.stop()
    }

    func cancel() {
        startRequestID = nil
        service?.cancel()
        reset()
    }

    func updatePreview(_ value: String) {
        previewTranscript = VoiceTranscript.normalized(value)
    }

    func consumePreview() -> (sessionID: SessionID, transcript: String)? {
        guard phase == .preview,
              let targetSessionID
        else { return nil }
        let transcript = VoiceTranscript.normalized(previewTranscript)
        guard !transcript.isEmpty else { return nil }
        reset()
        return (targetSessionID, transcript)
    }

    func consumePendingDelivery(id: UUID) -> PendingDelivery? {
        guard pendingDelivery?.id == id else { return nil }
        let delivery = pendingDelivery
        reset()
        return delivery
    }
}

private extension VoiceInputController {
    func monitorEvents(from service: any VoiceInputService) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await event in service.events {
                guard !Task.isCancelled else { return }
                self?.receive(event)
            }
        }
    }

    func receive(_ event: VoiceInputEvent) {
        switch event {
        case let .started(context): beginRecording(context)
        case let .inputLevel(level):
            // A cancelled capture may still deliver queued events: they must not repopulate a
            // reset presentation, whatever order the event loop runs them in.
            guard target != nil else { return }
            inputLevel = min(1, max(0, level))
        case let .partial(transcript):
            guard target != nil else { return }
            partialTranscript = VoiceTranscript.normalized(transcript)
        case let .processing(stage):
            guard target != nil else { return }
            processingStage = stage
            phase = .processing
        case let .finalized(result): finish(result)
        case let .failed(failure): fail(failure.message)
        case .cancelled: reset()
        }
    }

    /// The capture announced its inputs: only a running request or recording may take them.
    private func beginRecording(_ context: VoiceInputSessionContext) {
        guard target != nil, phase == .requestingPermission || phase == .recording else {
            service?.cancel()
            return
        }
        requestedLocaleIdentifier = context.requestedLocaleIdentifier
        effectiveLocaleIdentifier = context.effectiveLocaleIdentifier
        inputDeviceName = context.inputDeviceName
        preciseLocalTranscriptionEnabled = context.preciseLocalTranscriptionEnabled
        recordingStartedAt = Date()
        phase = .recording
    }

    /// A finished capture becomes the preview, or the failure when nothing was recognised.
    private func finish(_ result: VoiceInputResult) {
        guard target != nil else { return }
        previewTranscript = VoiceTranscript.normalized(result.transcript)
        phase = previewTranscript.isEmpty ? .failed : .preview
        guard !previewTranscript.isEmpty else {
            failureMessage = VoiceInputFailure.recognitionFailed.message
            return
        }
        guard let targetSessionID else { return }
        pendingDelivery = PendingDelivery(
            sessionID: targetSessionID,
            transcript: previewTranscript,
            action: deliveryAction,
            recognitionEngine: result.engine,
            fallbackMessage: result.fallbackMessage,
        )
    }

    func fail(_ message: String) {
        phase = .failed
        failureMessage = message
    }

    func resetPresentation() {
        partialTranscript = ""
        previewTranscript = ""
        failureMessage = nil
        requestedLocaleIdentifier = nil
        effectiveLocaleIdentifier = nil
        inputDeviceName = nil
        inputLevel = 0
        recordingStartedAt = nil
        processingStage = .finalizingLiveTranscript
        preciseLocalTranscriptionEnabled = false
        pendingDelivery = nil
        deliveryAction = .insert
    }

    func reset() {
        startRequestID = nil
        phase = .idle
        target = nil
        resetPresentation()
    }
}
