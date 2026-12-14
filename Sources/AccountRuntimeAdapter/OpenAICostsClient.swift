import CoreDomain
import Foundation

/// The OpenAI organization's spend in the current calendar month (UTC), from the admin-only
/// `GET /v1/organization/costs`. All project keys share this one budget; the endpoint reports no
/// balance, so a remainder exists only against an amount the user entered.
public struct OpenAICostsClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let credential: @Sendable () async -> String?
    private let transport: Transport

    public init(credential: (@Sendable () async -> String?)? = nil, transport: Transport? = nil) {
        self.credential = credential ?? { await ProviderBudgetKeyReader.read(.openAIAdmin) }
        self.transport = transport ?? ProviderBudgetTransport.live()
    }

    /// USD spent since the start of the month; a few pages at most (one bucket per day).
    public func monthSpend(now: Date = Date()) async throws -> Decimal {
        try await spend(since: Self.monthStart(now))
    }

    /// "Status prüfen" of the admin key: the HTTP status of one costs read (200, or 401/403 for a key
    /// that is rejected or lacks admin rights); `nil` without a stored key. A confirmed console stand
    /// in the usage source would otherwise hide a rejected key.
    public func onlineStatus(now: Date = Date()) async throws -> Int? {
        guard let key = await credential() else { return nil }
        var components = URLComponents(string: "https://api.openai.com/v1/organization/costs")
        components?.queryItems = [
            .init(name: "start_time", value: String(Int(Self.monthStart(now).timeIntervalSince1970))),
            .init(name: "limit", value: "1"),
        ]
        guard let url = components?.url else { throw ProviderBudgetError.response("OpenAI") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await transport(request)
        return (response as? HTTPURLResponse)?.statusCode
    }

    /// USD spent since a moment, counted in whole days from that day on (the endpoint's buckets
    /// are days), so the result errs towards more spent rather than less.
    public func spend(since start: Date) async throws -> Decimal {
        guard let key = await credential() else { throw ProviderBudgetError.credential("OpenAI") }
        var total: Decimal = 0
        var page: String?
        for _ in 0 ..< 4 {
            let result = try await read(key: key, start: start, page: page)
            total += result.spend
            guard let next = result.nextPage else { return total }
            page = next
        }
        return total
    }

    private func read(key: String, start: Date, page: String?) async throws -> (spend: Decimal, nextPage: String?) {
        var components = URLComponents(string: "https://api.openai.com/v1/organization/costs")
        components?.queryItems = [
            .init(name: "start_time", value: String(Int(start.timeIntervalSince1970))),
            .init(name: "bucket_width", value: "1d"), .init(name: "limit", value: "31"),
        ] + (page.map { [.init(name: "page", value: $0)] } ?? [])
        guard let url = components?.url else { throw ProviderBudgetError.response("OpenAI") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw ProviderBudgetError.response("OpenAI") }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw ProviderBudgetError.credential("OpenAI")
        }
        guard http.statusCode == 200, data.count < 1_000_000 else { throw ProviderBudgetError.response("OpenAI") }
        return try Self.decode(data)
    }

    public static func decode(_ data: Data) throws -> (spend: Decimal, nextPage: String?) {
        struct Page: Decodable {
            struct Bucket: Decodable { let results: [Result] }
            struct Result: Decodable { let amount: Amount? }
            let data: [Bucket]
            let hasMore: Bool?
            let nextPage: String?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let page = try decoder.decode(Page.self, from: data)
        let amounts = page.data.flatMap(\.results).compactMap(\.amount)
        guard amounts.allSatisfy({ $0.currency.lowercased() == "usd" && $0.value >= 0 }) else {
            throw ProviderBudgetError.response("OpenAI")
        }
        let next = page.hasMore == true ? page.nextPage : nil
        return (amounts.reduce(0) { $0 + $1.value }, next)
    }

    static func monthStart(_ now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar.dateInterval(of: .month, for: now)?.start ?? now
    }

    /// `value` arrives as a number; some clients have seen it as a string.
    struct Amount: Decodable {
        let value: Decimal
        let currency: String

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            currency = try container.decode(String.self, forKey: .currency)
            if let number = try? container.decode(Decimal.self, forKey: .value) {
                value = number
            } else if let text = try? container.decode(String.self, forKey: .value),
                      let number = Decimal(string: text) {
                value = number
            } else {
                throw ProviderBudgetError.response("OpenAI")
            }
        }

        private enum CodingKeys: String, CodingKey { case value, currency }
    }
}
