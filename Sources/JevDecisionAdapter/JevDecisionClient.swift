import CoreDomain
import Foundation

/// Jev on OpenRouter as the Cockpit's `DecisionService`. The model version is pinned so calibrated
/// thresholds stay valid; every call has a short timeout and throws on any failure so callers keep their
/// deterministic behaviour.
public actor JevDecisionClient: DecisionService {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let pinnedModel = "typesafe/jev-1.13-20260917"
    public static let endpoint = URL(string: "https://openrouter.ai/api/alpha/decisions")
    static let maximumResponseBytes = 64 * 1024
    private let model: String
    private let timeout: TimeInterval
    private let credentialReader: JevCredentialReader
    private let credentialTimeout: Duration
    private let transport: Transport

    public init(
        model: String = JevDecisionClient.pinnedModel,
        timeout: TimeInterval = 4,
        credentialTimeout: Duration = .seconds(1),
        credential: (@Sendable () -> String?)? = nil,
        transport: Transport? = nil,
    ) {
        self.model = model
        self.timeout = timeout
        credentialReader = credential.map { lookup in
            JevCredentialReader(credential: { lookup().map(JevCredentialOutcome.key) ?? .missing })
        } ?? JevCredentialReader.stored
        self.credentialTimeout = credentialTimeout
        self.transport = transport ?? JevDecisionClient.urlSessionTransport(timeout: timeout)
    }

    public func decide(state: DecisionState, questions: [DecisionQuestion]) async throws -> DecisionAnswers {
        guard let endpoint = Self.endpoint else { throw DecisionServiceError.transport("endpoint") }
        let outcome = await credentialReader.read(timeout: credentialTimeout)
        try Task.checkCancellation()
        let key: String
        switch outcome {
        case let .key(value): key = value
        case .missing: throw DecisionServiceError.missingKey
        // A slow or protected keychain read is not a missing key.
        case .unavailable: throw DecisionServiceError.transport("credential timeout")
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("Terminal Cockpit", forHTTPHeaderField: "X-Title")
        request.httpBody = try JevWireFormat.body(model: model, state: state, questions: questions)
        let started = ContinuousClock.now
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw DecisionServiceError.invalidResponse("http") }
        guard (200 ..< 300).contains(http.statusCode) else {
            if http.statusCode == 401 {
                credentialReader.invalidate()
            }
            throw DecisionServiceError.transport("HTTP \(http.statusCode)")
        }
        guard data.count <= Self.maximumResponseBytes else { throw DecisionServiceError.invalidResponse("size") }
        let elapsed = started.duration(to: .now)
        let latency = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return try JevWireFormat.decode(data, questions: questions, latency: latency)
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw DecisionServiceError.timeout
        } catch let error as DecisionServiceError {
            throw error
        } catch {
            throw DecisionServiceError.transport(String(describing: type(of: error)))
        }
    }

    static func urlSessionTransport(timeout: TimeInterval) -> Transport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        return { request in try await session.data(for: request) }
    }
}
