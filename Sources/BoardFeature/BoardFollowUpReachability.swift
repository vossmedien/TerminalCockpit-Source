import CoreDomain
import Foundation

public enum BoardFollowUpReachability {
    public static let timeout: TimeInterval = 10

    /// Whether the address answers publicly (2xx/3xx) within `timeout`: `HEAD`, and `GET` where a server refuses
    /// `HEAD` (403/405).
    public static func probe(_ url: URL) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        func status(_ method: String) async -> Int? {
            var request = URLRequest(
                url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout,
            )
            request.httpMethod = method
            request.httpShouldHandleCookies = false
            guard let (_, response) = try? await session.data(for: request) else { return nil }
            return (response as? HTTPURLResponse)?.statusCode
        }
        var answer = await status("HEAD")
        if answer == 403 || answer == 405 {
            answer = await status("GET")
        }
        return answer.map { (200 ..< 400).contains($0) } ?? false
    }
}

public enum LiveAssertionCheck {
    public enum Result: Equatable, Sendable {
        case passed(status: Int)
        case failed(String)
        case protected(status: Int)
    }

    public static func run(_ assertion: LiveEndState.Assertion) async -> Result {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(
            url: assertion.url, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: BoardFollowUpReachability.timeout,
        )
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { return .failed("Abruf fehlgeschlagen") }
        let body = String(bytes: data.prefix(5_000_000), encoding: .utf8)
            ?? String(bytes: data.prefix(5_000_000), encoding: .isoLatin1) ?? ""
        return judge(status: status, body: body, text: assertion.text)
    }

    static func judge(status: Int, body: String, text: String) -> Result {
        if [401, 403].contains(status) {
            return .protected(status: status)
        }
        guard (200 ..< 300).contains(status) else { return .failed("HTTP \(status)") }
        return body.contains(text) ? .passed(status: status) : .failed("Text nicht gefunden (HTTP \(status))")
    }
}
