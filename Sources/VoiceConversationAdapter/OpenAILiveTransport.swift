import Foundation
import VoiceConversationAPI
import VoiceConversationFeature

/// Native personal-client transport. Never logs request headers or provider payloads.
@MainActor
public final class OpenAILiveTransport: VoiceLiveTransport {
    public var onEvent: (@MainActor (VoiceLiveEvent) -> Void)?
    private let credential: @MainActor () async throws -> String?
    private let model: @MainActor () -> String
    /// The user's standing instruction for every session, read at each connect.
    private let standingInstruction: @MainActor () -> String
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var startTimeout: Task<Void, Never>?
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var closeContinuation: CheckedContinuation<Void, Never>?
    private var closing = false
    private var connecting = false
    private var finalized = false
    private var epoch = UUID()

    public init(
        credential: @escaping @MainActor () async throws -> String? = { try await OpenAILiveCredential.read() },
        model: @escaping @MainActor () -> String = { OpenAILiveModelCatalog.selectedModel() },
        standingInstruction: @escaping @MainActor () -> String = { "" },
    ) {
        self.credential = credential
        self.model = model
        self.standingInstruction = standingInstruction
    }

    public func connect(history: [VoiceConversationMessage], context: String) async throws {
        guard socket == nil, !connecting else { throw VoiceConversationFailure.protocolFailure }
        epoch = UUID()
        let attempt = epoch
        connecting = true
        defer {
            if epoch == attempt {
                connecting = false
            }
        }
        closing = false
        finalized = false
        let key = try await credential()
        try Task.checkCancellation()
        guard epoch == attempt, !closing else { throw CancellationError() }
        guard let key, !key.isEmpty else { throw VoiceConversationFailure.missingCredential }
        let chosen = model()
        let standing = standingInstruction()
        // The key read for this session also refreshes the model list; nothing else decrypts it.
        Task.detached(priority: .utility) { await OpenAILiveModelCatalog.refreshIfStale(key: key) }
        let socket = startSocket(key: key)
        receiver = Task { [weak self] in await self?.receive(socket, epoch: attempt) }
        try await withCheckedThrowingContinuation { continuation in
            readyContinuation = continuation
            startTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self, epoch == attempt else { return }
                fail(VoiceConversationFailure.unavailable)
            }
            Task { [weak self] in
                do {
                    try await self?.send(OpenAILiveProtocol.start(
                        history: history, context: context, model: chosen, standingInstruction: standing,
                    ))
                } catch {
                    guard let self, epoch == attempt else { return }
                    fail(VoiceConversationFailure.unavailable)
                }
            }
        }
    }

    public func sendAudio(_ data: Data) async throws {
        guard !closing, data.count % 2 == 0 else { return }
        try await send(["type": "session.input_audio.append", "audio": data.base64EncodedString()])
    }

    private func startSocket(key: String) -> URLSessionWebSocketTask {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config)
        self.session = session
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/live/sessions")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 2_000_000
        self.socket = socket
        socket.resume()
        return socket
    }

    public func setMuted(_ muted: Bool) async throws {
        try await send([
            "type": muted ? "session.input_audio.mute" : "session.input_audio.unmute",
            "event_id": UUID().uuidString,
        ])
    }

    public func sendContext(_ text: String, delegationID: String?, speak: Bool) async throws {
        guard !closing else { return }
        try await send([
            "type": speak ? "session.commentary.append" : "session.thinking.append",
            "event_id": UUID().uuidString, "delegation_id": delegationID as Any? ?? NSNull(),
            // Each append permits 500 tokens. A UTF-8 byte ceiling remains conservative for
            // languages/code whose character-to-token ratio is much higher than German prose.
            "content": VoiceTextLimit.prefix(text, utf8Bytes: 480),
        ])
    }

    public func close() async {
        guard socket != nil else {
            epoch = UUID()
            connecting = false
            return
        }
        guard !closing else { return }
        closing = true
        let attempt = epoch
        startTimeout?.cancel()
        readyContinuation?.resume(throwing: CancellationError())
        readyContinuation = nil
        if !finalized {
            await withCheckedContinuation { continuation in
                closeContinuation = continuation
                Task { [weak self] in
                    guard let self else { return }
                    try? await send(["type": "session.close", "event_id": UUID().uuidString])
                    try? await Task.sleep(for: .seconds(5))
                    guard epoch == attempt else { return }
                    finishClose()
                }
            }
        }
        if epoch == attempt {
            release()
        }
    }

    private func receive(_ socket: URLSessionWebSocketTask, epoch: UUID) async {
        do {
            // Abfrageschleife: blockierendes Lesen des Live-Stroms, kein Polling; endet mit Abbruch oder Epochenwechsel.
            while !Task.isCancelled, self.epoch == epoch {
                let message = try await socket.receive()
                guard self.epoch == epoch else { return }
                let data = try Self.data(from: message)
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw VoiceConversationFailure.protocolFailure
                }
                if let event = try OpenAILiveProtocol.decode(object) {
                    handle(event)
                }
                if object["type"] as? String == "session.closed" {
                    finalized = true
                    onEvent?(.closed)
                    finishClose()
                    return
                }
            }
        } catch {
            guard self.epoch == epoch else { return }
            if closing {
                finishClose()
            } else {
                fail(VoiceConversationFailure.connectionLost)
            }
        }
    }

    private static func data(from message: URLSessionWebSocketTask.Message) throws -> Data {
        switch message {
        case let .string(value): return Data(value.utf8)
        case let .data(value): return value
        @unknown default: throw VoiceConversationFailure.protocolFailure
        }
    }

    private func handle(_ event: VoiceLiveEvent) {
        if case .ready = event {
            startTimeout?.cancel()
            readyContinuation?.resume()
            readyContinuation = nil
        }
        if case let .failed(message) = event {
            readyContinuation?.resume(throwing: VoiceConversationFailure.providerRejected(message))
            readyContinuation = nil
        }
        onEvent?(event)
    }

    private func send(_ object: [String: Any]) async throws {
        guard let socket else { throw VoiceConversationFailure.connectionLost }
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else { throw VoiceConversationFailure.protocolFailure }
        try await socket.send(.string(text))
    }

    private func fail(_ error: VoiceConversationFailure) {
        readyContinuation?.resume(throwing: error)
        readyContinuation = nil
        onEvent?(.failed(error.localizedDescription))
        finishClose()
        release()
    }

    private func finishClose() {
        closeContinuation?.resume()
        closeContinuation = nil
    }

    private func release() {
        epoch = UUID()
        startTimeout?.cancel()
        receiver?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
    }
}
