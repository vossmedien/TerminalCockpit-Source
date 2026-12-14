@preconcurrency import AVFoundation
import Foundation
import VoiceInputFeature

/// Dictation streamed to Soniox while speaking: live text appears at once, and on stop the
/// service asks Soniox to finalize and delivers the text within about a second.
@MainActor
public final class SonioxVoiceInputService: VoiceInputService {
    public let events: AsyncStream<VoiceInputEvent>
    private let continuation: AsyncStream<VoiceInputEvent>.Continuation
    private let credentials: SonioxCredentialStore
    private var socket: URLSessionWebSocketTask?
    private var capture: SonioxAudioCapture?
    private var transcript = SonioxTranscript()
    private var receiveTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var isStopping = false
    static let finalizeTimeout: Duration = .seconds(4)

    public init(credentials: SonioxCredentialStore) {
        self.credentials = credentials
        (events, continuation) = AsyncStream<VoiceInputEvent>.makeStream()
    }

    public var cloudCredentials: (any VoiceCloudCredentialStoring)? {
        credentials
    }

    public var isConfigured: Bool {
        credentials.hasKey
    }

    public func supportedLocaleIdentifiers() async -> [String] {
        ["de-DE", "en-US", "en-GB", "fr-FR", "es-ES", "it-IT", "nl-NL"]
    }

    public func start(localeIdentifier: String, recognitionContext: VoiceInputRecognitionContext) async throws {
        isStopping = false
        guard let key = credentials.key() else { throw VoiceInputServiceError(.recognizerUnavailable) }
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceInputServiceError(.microphoneDenied) }
        let terms = recognitionContext.customTerms + [recognitionContext.projectName].compactMap(\.self)
        let configuration = try SonioxProtocol.configuration(
            localeIdentifier: localeIdentifier,
            terms: terms,
        )
        let socket = Self.socket(apiKey: key)
        self.socket = socket
        socket.resume()
        try await Self.sendStart(configuration, over: socket) { [weak self] in self?.socket = nil }
        transcript = SonioxTranscript()
        let capture = SonioxAudioCapture()
        let relay = SonioxEventRelay(service: self)
        capture.onChunk = { [weak self] data in
            let receiver = self
            socket.send(.data(data)) { [receiver] error in
                guard error != nil else { return }
                Task { @MainActor [weak receiver = receiver] in
                    receiver?.failTransport(expectedSocket: socket)
                }
            }
        }
        capture.onLevel = { level in relay.level(level) }
        do {
            try capture.start()
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        self.capture = capture
        receive(from: socket)
        continuation.yield(.started(.init(
            requestedLocaleIdentifier: localeIdentifier, effectiveLocaleIdentifier: localeIdentifier,
            inputDeviceName: capture.inputDeviceName,
        )))
    }

    private static func sendStart(
        _ configuration: String, over socket: URLSessionWebSocketTask,
        clear: @escaping @MainActor @Sendable () -> Void,
    ) async throws {
        do {
            try await socket.send(.string(configuration))
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            clear()
            throw error
        }
    }

    private static func socket(apiKey: String) -> URLSessionWebSocketTask {
        var request = URLRequest(url: SonioxProtocol.endpoint)
        for (name, value) in SonioxProtocol.authorizationHeaders(apiKey: apiKey) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return URLSession.shared.webSocketTask(with: request)
    }

    /// Stops the microphone, asks Soniox to finalize and ends the stream; the result follows
    /// with the "finished" message, or after a short timeout with what has arrived.
    public func stop() {
        guard let socket, !isStopping else { return }
        isStopping = true
        capture?.stop()
        capture = nil
        continuation.yield(.processing(.finalizingLiveTranscript))
        socket.send(.string(SonioxProtocol.finalizeMessage)) { _ in }
        // Soniox ends a stream on an empty *text* frame; an empty binary frame is only silence.
        socket.send(.string("")) { _ in }
        finishTask = Task { [weak self] in
            try? await Task.sleep(for: Self.finalizeTimeout)
            self?.finish()
        }
    }

    public func cancel() {
        isStopping = true
        capture?.stop()
        capture = nil
        tearDown()
        continuation.yield(.cancelled)
    }

    fileprivate func publishLevel(_ level: Double) {
        continuation.yield(.inputLevel(level))
    }

    private func receive(from socket: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            // Abfrageschleife: blockierendes Lesen der Soniox-Antworten, kein Polling; Grenze ist das Ende der Diktatsitzung.
            while !Task.isCancelled {
                guard let message = try? await socket.receive() else {
                    self?.ended(socket)
                    return
                }
                guard case let .string(text) = message else { continue }
                self?.handle(text)
            }
        }
    }

    /// A socket that closes before any transcript (e.g. a rejected handshake) is a
    /// failure, not a successful empty dictation.
    private func ended(_ expected: URLSessionWebSocketTask) {
        guard socket === expected else { return }
        if transcript.text.isEmpty, !isStopping {
            failTransport(expectedSocket: expected)
        } else {
            finish()
        }
    }

    private func handle(_ message: String) {
        transcript.apply(message)
        if let error = transcript.errorMessage {
            tearDown()
            continuation.yield(.failed(.recognitionFailed))
            _ = error
            return
        }
        if transcript.isFinished {
            finish()
        } else if !transcript.text.isEmpty {
            continuation.yield(.partial(transcript.text))
        }
    }

    private func finish() {
        guard socket != nil else { return }
        let text = transcript.text
        tearDown()
        continuation.yield(.finalized(.init(transcript: text, engine: .cloudStreaming)))
    }

    /// A rejected audio chunk means the remote stream can no longer receive the user's words.
    /// Stop the microphone and make the failure visible instead of leaving a recording-looking UI.
    private func failTransport(expectedSocket: URLSessionWebSocketTask) {
        guard socket === expectedSocket, !isStopping else { return }
        tearDown()
        continuation.yield(.failed(.recognitionFailed))
    }

    private func tearDown() {
        capture?.stop()
        capture = nil
        finishTask?.cancel()
        receiveTask?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }
}

/// Carries input levels from the audio thread to the service.
private final class SonioxEventRelay: @unchecked Sendable {
    private weak var service: SonioxVoiceInputService?

    init(service: SonioxVoiceInputService) {
        self.service = service
    }

    func level(_ level: Double) {
        Task { @MainActor [weak service] in service?.publishLevel(level) }
    }
}
