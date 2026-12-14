import CoreDomain
import Foundation

/// TC#344: whether a follow-up's address answers publicly, for a `reachable` condition. A plain read-only request
/// (no cookies, no credentials), off the main thread: AppShell only passes it to `BoardFollowUpService.run`.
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

/// TC#344 point 3: the Cockpit runs a lead's `Live: https://… enthält <Text>` line itself before it books an
/// `accepted`: one read-only GET (no cookies, no credentials, `timeout`), off the main thread. A page behind
/// access protection (401/403) cannot be read without credentials, whose source is not decided; such a line keeps
/// the old judgement and says so. Every other answer either proves the text or refuses the acceptance.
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
        guard sameSite(assertion.url, response.url) else { return .failed("Weiterleitung auf einen anderen Host") }
        return judge(status: status, body: body, text: assertion.text)
    }

    /// A redirect may add or drop `www.` and must stay on https; any other host proves nothing about the asked
    /// address (a parked or foreign page could contain the text).
    static func sameSite(_ asked: URL, _ answered: URL?) -> Bool {
        guard let answered, answered.scheme == "https" else { return false }
        func bare(_ url: URL) -> String {
            let host = (url.host ?? "").lowercased()
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return bare(asked) == bare(answered)
    }

    static func judge(status: Int, body: String, text: String) -> Result {
        if [401, 403].contains(status) {
            return .protected(status: status)
        }
        guard (200 ..< 300).contains(status) else { return .failed("HTTP \(status)") }
        return body.contains(text) ? .passed(status: status) : .failed("Text nicht gefunden (HTTP \(status))")
    }
}
