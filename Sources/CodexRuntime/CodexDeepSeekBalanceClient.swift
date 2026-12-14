import Foundation

public struct CodexDeepSeekBalance: Sendable {
    public struct Entry: Sendable {
        public let currency: String
        public let total: Decimal
        public let granted: Decimal
        public let toppedUp: Decimal

        public init(
            currency: String,
            total: Decimal,
            granted: Decimal,
            toppedUp: Decimal,
        ) {
            self.currency = currency
            self.total = total
            self.granted = granted
            self.toppedUp = toppedUp
        }
    }

    public let isAvailable: Bool
    public let entries: [Entry]

    public init(isAvailable: Bool, entries: [Entry]) {
        self.isAvailable = isAvailable
        self.entries = entries
    }
}

public enum CodexDeepSeekBalanceError: LocalizedError, Sendable {
    case authenticationRequired
    case unavailable
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .authenticationRequired:
            String(localized: "Die DeepSeek-Authentifizierung ist nicht verfügbar.", bundle: .main)
        case .unavailable:
            String(localized: "Das DeepSeek-Guthaben ist momentan nicht verfügbar.", bundle: .main)
        case .invalidResponse:
            String(localized: "DeepSeek hat eine ungültige Guthabenantwort geliefert.", bundle: .main)
        }
    }
}

public actor CodexDeepSeekBalanceClient {
    private static let maximumResponseBytes = 64 * 1024
    private static let endpoint = URL(string: "https://api.deepseek.com/user/balance")

    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(
            configuration: configuration,
            delegate: CodexDeepSeekNoRedirectDelegate(),
            delegateQueue: nil,
        )
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func read(profileID: UUID) async throws -> CodexDeepSeekBalance {
        guard let endpoint = Self.endpoint else { throw CodexDeepSeekBalanceError.invalidResponse }
        let key = try credential(profileID: profileID)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch {
            throw CodexDeepSeekBalanceError.unavailable
        }

        guard let http = response as? HTTPURLResponse else {
            throw CodexDeepSeekBalanceError.invalidResponse
        }
        if http.statusCode == 401 {
            throw CodexDeepSeekBalanceError.authenticationRequired
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw CodexDeepSeekBalanceError.unavailable
        }
        guard data.count <= Self.maximumResponseBytes else {
            throw CodexDeepSeekBalanceError.invalidResponse
        }
        return try decode(data)
    }
}

private extension CodexDeepSeekBalanceClient {
    func credential(profileID: UUID) throws -> String {
        let data: Data
        do {
            data = try CodexProviderCredential.read(profileID: profileID)
        } catch {
            throw CodexDeepSeekBalanceError.authenticationRequired
        }
        guard let key = String(data: data, encoding: .utf8), key.hasPrefix("sk-"),
              key.count > 8, key.count <= 512,
              key.unicodeScalars.allSatisfy({ (33 ... 126).contains($0.value) }) else {
            throw CodexDeepSeekBalanceError.authenticationRequired
        }
        return key
    }

    func decode(_ data: Data) throws -> CodexDeepSeekBalance {
        let response: BalanceResponse
        do {
            response = try JSONDecoder().decode(BalanceResponse.self, from: data)
        } catch {
            throw CodexDeepSeekBalanceError.invalidResponse
        }
        var currencies = Set<String>()
        let entries = try response.balanceInfos.map { value in
            guard ["CNY", "USD"].contains(value.currency), currencies.insert(value.currency).inserted,
                  let total = Self.decimal(value.totalBalance),
                  let granted = Self.decimal(value.grantedBalance),
                  let toppedUp = Self.decimal(value.toppedUpBalance) else {
                throw CodexDeepSeekBalanceError.invalidResponse
            }
            return CodexDeepSeekBalance.Entry(
                currency: value.currency,
                total: total,
                granted: granted,
                toppedUp: toppedUp,
            )
        }
        return CodexDeepSeekBalance(isAvailable: response.isAvailable, entries: entries)
    }

    static func decimal(_ value: String) -> Decimal? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let integer = parts.first, !integer.isEmpty else { return nil }
        let unsignedInteger = integer.first == "-" ? integer.dropFirst() : integer[...]
        guard !unsignedInteger.isEmpty, isASCIIDigits(unsignedInteger),
              unsignedInteger.count == 1 || unsignedInteger.first != "0" else { return nil }
        if parts.count == 2, parts[1].isEmpty || !isASCIIDigits(parts[1]) {
            return nil
        }
        guard value.count <= 64,
              let result = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              !result.isNaN else { return nil }
        return result
    }

    static func isASCIIDigits(_ value: Substring) -> Bool {
        value.utf8.allSatisfy { (48 ... 57).contains($0) }
    }
}

private struct BalanceResponse: Decodable {
    let isAvailable: Bool
    let balanceInfos: [BalanceEntry]

    private enum CodingKeys: String, CodingKey {
        case isAvailable = "is_available"
        case balanceInfos = "balance_infos"
    }
}

private struct BalanceEntry: Decodable {
    let currency: String
    let totalBalance: String
    let grantedBalance: String
    let toppedUpBalance: String

    private enum CodingKeys: String, CodingKey {
        case currency
        case totalBalance = "total_balance"
        case grantedBalance = "granted_balance"
        case toppedUpBalance = "topped_up_balance"
    }
}

private final class CodexDeepSeekNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        completionHandler(nil)
    }
}
