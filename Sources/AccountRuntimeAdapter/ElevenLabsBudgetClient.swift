import CodexAPI
import Foundation
import Synchronization

/// ElevenLabs' character allowance for the current billing period, from `GET /v1/user/subscription`.
public struct ElevenLabsBudget: Equatable, Sendable {
    public let used: Int
    public let limit: Int
    public let resetsAt: Date?

    var usedPercent: Double {
        limit > 0 ? 100 * Double(used) / Double(limit) : 100
    }
}

public struct ElevenLabsBudgetClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let credential: @Sendable () async -> String?
    private let transport: Transport

    public init(
        credential: (@Sendable () async -> String?)? = nil, transport: Transport? = nil,
    ) {
        self.credential = credential ?? { await ProviderBudgetKeyReader.read(.elevenLabs) }
        self.transport = transport ?? ProviderBudgetTransport.live()
    }

    public func read() async throws -> ElevenLabsBudget {
        guard let key = await credential() else { throw ProviderBudgetError.credential("ElevenLabs") }
        guard let url = URL(string: "https://api.elevenlabs.io/v1/user/subscription") else {
            throw ProviderBudgetError.response("ElevenLabs")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw ProviderBudgetError.response("ElevenLabs") }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw ProviderBudgetError.credential("ElevenLabs")
        }
        guard http.statusCode == 200, data.count < 65536 else { throw ProviderBudgetError.response("ElevenLabs") }
        return try Self.decode(data)
    }

    public static func decode(_ data: Data) throws -> ElevenLabsBudget {
        struct Response: Decodable {
            let characterCount: Int
            let characterLimit: Int
            let nextCharacterCountResetUnix: Int?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let value = try decoder.decode(Response.self, from: data)
        guard value.characterCount >= 0, value.characterLimit >= 0 else {
            throw ProviderBudgetError.response("ElevenLabs")
        }
        return .init(
            used: value.characterCount, limit: value.characterLimit,
            resetsAt: value.nextCharacterCountResetUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) },
        )
    }
}

public enum ProviderBudgetError: Error, LocalizedError, Equatable {
    case credential(String)
    case response(String)

    public var errorDescription: String? {
        switch self {
        case let .credential(provider):
            "\(provider)-Schlüssel fehlt, ist für das Cockpit nicht freigegeben oder wurde abgelehnt."
        case let .response(provider): "\(provider) hat keinen gültigen Stand geliefert."
        }
    }
}

enum ProviderBudgetTransport {
    /// Ephemeral, without redirects: the key goes to the provider's host and nowhere else.
    /// One session for the process: a session holds its delegate until it is invalidated, and the
    /// readers are built on every usage tick, so a session per reader leaked one each time (W4,
    /// 30 070 live sessions after 24 h in build 2011).
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    /// Delegates built since launch; one session means one delegate (regression check for the leak).
    static let delegatesCreated = Mutex(0)

    static func live() -> @Sendable (URLRequest) async throws -> (Data, URLResponse) {
        { try await session.data(for: $0) }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        override init() {
            ProviderBudgetTransport.delegatesCreated.withLock { $0 += 1 }
            super.init()
        }

        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void,
        ) {
            completionHandler(nil)
        }
    }
}
