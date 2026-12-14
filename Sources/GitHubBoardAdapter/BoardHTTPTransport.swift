import Foundation
import Synchronization

/// One HTTP call to the GitHub API. `path` is relative to the API host; the adapter sets all headers.
public struct BoardHTTPRequest: Sendable, CustomStringConvertible {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, path: String, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }

    /// Method and path only: headers carry the token and must never reach a log.
    public var description: String {
        "\(method) \(path)"
    }
}

public struct BoardHTTPResponse: Sendable {
    public var status: Int
    /// Header names are lowercased.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public protocol BoardHTTPTransport: Sendable {
    func send(_ request: BoardHTTPRequest) async throws -> BoardHTTPResponse
}

/// GitHub's rate limit of one resource (`core` for REST, `graphql`) as its last answer said (TC#198).
public struct BoardRateLimit: Sendable, Equatable {
    public var limit: Int?
    public var remaining: Int
    public var resetAt: Date

    public init(limit: Int?, remaining: Int, resetAt: Date) {
        self.limit = limit
        self.remaining = remaining
        self.resetAt = resetAt
    }
}

/// Remembers the `x-ratelimit-*` headers of every board answer, per resource, so AppShell can say when an
/// empty limit resets instead of a plain read failure. Holds no token and no body.
public final class BoardRateLimitMeter: Sendable {
    /// The meter of the real transport; one per app, since the limit belongs to the token, not the adapter.
    public static let shared = BoardRateLimitMeter()

    private struct Latest {
        var resetAt: Date?
        var retryAfterAt: Date?
    }

    private struct State {
        var readings: [String: BoardRateLimit] = [:]
        var latest: Latest?
    }

    private let state = Mutex(State())

    public init() {}

    /// The last reading per resource.
    public var readings: [String: BoardRateLimit] {
        state.withLock { $0.readings }
    }

    /// Takes the reading of one answer; an answer without usable headers changes nothing.
    public func record(_ response: BoardHTTPResponse, now: Date = Date()) {
        let reading = Self.parseReading(response.headers)
        let retryAfterAt = Self.parseRetryAfter(response, remaining: reading?.value.remaining)?.resolve(now: now)
        guard reading != nil || retryAfterAt != nil else { return }
        state.withLock {
            if let reading {
                $0.readings[reading.resource] = reading.value
            }
            $0.latest = Latest(resetAt: reading?.value.resetAt, retryAfterAt: retryAfterAt)
        }
    }

    /// The latest reset of an empty resource still ahead of `now`; nil while every resource has a remainder.
    public func exhaustedUntil(now: Date) -> Date? {
        readings.values.filter { $0.remaining == 0 && $0.resetAt > now }.map(\.resetAt).max()
    }

    /// When a refused request may be sent again: for HTTP 429 with remaining points, `Retry-After` takes
    /// precedence over `x-ratelimit-reset`; otherwise the reset of the last answer, which is the refusal itself.
    /// GraphQL refuses a query costing more points than remain, so its answer may still show a remainder.
    public func resetAfterRefusal(now: Date) -> Date? {
        guard let latest = state.withLock({ $0.latest }) else { return exhaustedUntil(now: now) }
        if let retryAt = latest.retryAfterAt {
            return retryAt > now ? retryAt : exhaustedUntil(now: now)
        }
        guard let resetAt = latest.resetAt, resetAt > now else { return exhaustedUntil(now: now) }
        return resetAt
    }

    private static func parseReading(_ headers: [String: String]) -> (resource: String, value: BoardRateLimit)? {
        guard let remaining = headers["x-ratelimit-remaining"].flatMap({ Int($0) }),
              let reset = headers["x-ratelimit-reset"].flatMap({ TimeInterval($0) }) else { return nil }
        let resource = headers["x-ratelimit-resource"] ?? "core"
        let reading = BoardRateLimit(
            limit: headers["x-ratelimit-limit"].flatMap { Int($0) },
            remaining: remaining,
            resetAt: Date(timeIntervalSince1970: reset),
        )
        return (resource, reading)
    }

    private static func parseRetryAfter(_ response: BoardHTTPResponse, remaining: Int?) -> BoardRetryAfter? {
        guard response.status == 429, (remaining ?? 1) > 0,
              let raw = response.headers["retry-after"] else { return nil }
        return BoardRetryAfter.parse(raw)
    }
}

/// The real transport against `https://api.github.com`. Ephemeral session: no cookies, no disk cache.
public struct URLSessionBoardTransport: BoardHTTPTransport {
    private let baseURL: String
    private let session: URLSession
    private let meter: BoardRateLimitMeter

    public init(
        baseURL: String = "https://api.github.com", timeout: TimeInterval = 15, meter: BoardRateLimitMeter = .shared,
    ) {
        self.baseURL = baseURL
        self.meter = meter
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: BoardHTTPRequest) async throws -> BoardHTTPResponse {
        guard let url = URL(string: baseURL + request.path) else {
            throw GitHubBoardError.malformedResponse
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await session.data(for: urlRequest, delegate: RedirectRefusal())
        guard let http = response as? HTTPURLResponse else { throw GitHubBoardError.malformedResponse }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String {
                headers[name.lowercased()] = value
            }
        }
        let answer = BoardHTTPResponse(status: http.statusCode, headers: headers, body: data)
        meter.record(answer)
        return answer
    }
}

/// Lab-only transport wrapper returning HTTP 403 with `x-ratelimit-remaining: 0` and a near-future
/// `x-ratelimit-reset` until `resetAt`, then forwarding to `underlying` (TC#332). Never used outside
/// explicit isolated lab launches.
public struct SimulatedRateLimitBoardTransport: BoardHTTPTransport {
    private let underlying: any BoardHTTPTransport
    private let resetAt: Date
    private let meter: BoardRateLimitMeter
    private let now: @Sendable () -> Date

    public init(
        underlying: any BoardHTTPTransport,
        resetAt: Date,
        meter: BoardRateLimitMeter = .shared,
        now: @escaping @Sendable () -> Date = Date.init,
    ) {
        self.underlying = underlying
        self.resetAt = resetAt
        self.meter = meter
        self.now = now
    }

    public func send(_ request: BoardHTTPRequest) async throws -> BoardHTTPResponse {
        let current = now()
        if current < resetAt {
            let resource = request.path == "/graphql" || request.path.hasPrefix("/graphql?") ? "graphql" : "core"
            let headers = [
                "x-ratelimit-resource": resource,
                "x-ratelimit-limit": "5000",
                "x-ratelimit-used": "5000",
                "x-ratelimit-remaining": "0",
                "x-ratelimit-reset": String(Int(ceil(resetAt.timeIntervalSince1970))),
            ]
            let response = BoardHTTPResponse(
                status: 403,
                headers: headers,
                body: Data(#"{"message":"API rate limit exceeded (simulated)"}"#.utf8),
            )
            meter.record(response, now: current)
            return response
        }
        return try await underlying.send(request)
    }
}

public enum BoardTransportFactory {
    public static func live(
        baseURL: String = "https://api.github.com",
        simulatedRateLimitResetAt: Date? = nil,
    ) -> any BoardHTTPTransport {
        let base = URLSessionBoardTransport(baseURL: baseURL)
        if let simulatedRateLimitResetAt {
            return SimulatedRateLimitBoardTransport(underlying: base, resetAt: simulatedRateLimitResetAt)
        }
        return base
    }
}

/// The adapter follows a redirect itself, on the API host only (#31): URLSession would otherwise
/// forward the request, headers included, wherever `Location` points.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
    ) async -> URLRequest? {
        nil
    }
}

/// Parses RFC 7231 `Retry-After` values (delta-seconds or HTTP-date) for HTTP 429 refusals (TC#225).
private enum BoardRetryAfter: Equatable {
    case deltaSeconds(TimeInterval)
    case httpDate(Date)

    private static let httpDateFormats = [
        "EEE, dd MMM yyyy HH:mm:ss 'GMT'",
        "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
        "EEE MMM d HH:mm:ss yyyy",
    ]

    func resolve(now: Date) -> Date {
        switch self {
        case let .deltaSeconds(seconds):
            now.addingTimeInterval(seconds)
        case let .httpDate(date):
            date
        }
    }

    static func parse(_ raw: String) -> BoardRetryAfter? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.allSatisfy({ $0.isASCII && $0.isNumber }), let seconds = Int(value) {
            return .deltaSeconds(TimeInterval(seconds))
        }
        guard let date = parseHTTPDate(value) else { return nil }
        return .httpDate(date)
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        formatter.calendar = calendar
        formatter.isLenient = false
        for format in httpDateFormats {
            formatter.dateFormat = format
            let candidate = format == "EEE MMM d HH:mm:ss yyyy"
                ? value.split(separator: " ").joined(separator: " ")
                : value
            if let date = formatter.date(from: candidate) {
                return date
            }
        }
        return nil
    }
}
