import CoreDomain
import Foundation

/// Read-only account credits, shared by Jev and any other models using this OpenRouter account.
public actor OpenRouterBalanceClient {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let reader: JevCredentialReader
    private let transport: Transport

    public init(
        credential: (@Sendable () -> String?)? = nil,
        transport: Transport? = nil,
    ) {
        reader = credential.map { lookup in
            JevCredentialReader(credential: { lookup().map(JevCredentialOutcome.key) ?? .missing })
        } ?? JevCredentialReader.stored
        self.transport = transport ?? Self.liveTransport()
    }

    public func read() async throws -> AccountCreditBalance {
        guard case let .key(key) = await reader.read(timeout: .seconds(1)) else { throw BalanceError.credential }
        try Task.checkCancellation()
        guard let url = URL(string: "https://openrouter.ai/api/v1/credits") else { throw BalanceError.response }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw BalanceError.response }
        if http.statusCode == 401 {
            reader.invalidate()
            throw BalanceError.credential
        }
        if http.statusCode == 403 {
            throw BalanceError.permission
        }
        guard http.statusCode == 200, data.count < 65536 else { throw BalanceError.response }
        return try Self.decode(data)
    }

    /// "Status prüfen": the HTTP status of the same `/credits` read (200, or 401 for a rejected key);
    /// `nil` when no key is stored. The usage source maps a 401 like a missing key, so the check asks itself.
    public func onlineStatus() async throws -> Int? {
        guard case let .key(key) = await reader.read(timeout: .seconds(1)),
              let url = URL(string: "https://openrouter.ai/api/v1/credits") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await transport(request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 401 {
            reader.invalidate()
        }
        return status
    }

    public static func decode(_ data: Data) throws -> AccountCreditBalance {
        struct Response: Decodable {
            struct Credits: Decodable { let totalCredits: Decimal; let totalUsage: Decimal }
            let data: Credits
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let value = try decoder.decode(Response.self, from: data).data
        guard !value.totalCredits.isNaN, !value.totalUsage.isNaN,
              value.totalCredits >= 0, value.totalUsage >= 0 else { throw BalanceError.response }
        let remaining = value.totalCredits - value.totalUsage
        return AccountCreditBalance(
            isAvailable: remaining > 0,
            amounts: [.init(currency: "USD", total: remaining, granted: 0, toppedUp: 0)],
            hasFundingBreakdown: false,
        )
    }

    private static func liveTransport() -> Transport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        return { try await session.data(for: $0) }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void,
        ) {
            completionHandler(nil)
        }
    }

    public enum BalanceError: Error, LocalizedError {
        case credential, permission, response
        public var errorDescription: String? {
            switch self {
            case .credential: "OpenRouter-Zugang fehlt oder ist nicht lesbar."
            case .permission: "OpenRouter gibt das Guthaben für diesen Schlüssel nicht frei."
            case .response: "OpenRouter hat keinen gültigen Guthabenstand geliefert."
            }
        }
    }
}
