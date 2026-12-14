import Foundation
import os

/// The in-process route to a tile's own running OpenCode service (lab 19.11.2026, ADR 0039). Prompts
/// (`OpenCodeSessionPrompt`) and goals (`OpenCodeGoalCommand`) carry the user's text only in a request
/// body: never in a process argument list (`ps`, `pkill -f`) and never in a file. The service's registry
/// in the tile's state home names its loopback URL and the password it generated; OpenCode's own CLI
/// authenticates with exactly these (HTTP Basic, user `opencode`). Without that registry nothing is sent.
enum OpenCodeServiceClient {
    /// The tile service's address and password, read from its own registry.
    struct Service: Equatable {
        let url: URL
        let password: String
    }

    /// The running service of exactly this environment: the registry `opencode/service.json` in its state
    /// home (`XDG_STATE_HOME`, else `HOME/.local/state`), which `opencode service status` reads too. Only a
    /// plain loopback URL counts, so the password never leaves the machine, and only while the recorded
    /// service process still lives: a stale registry whose port another process took gets nothing.
    static func service(environment: [String: String]) -> Service? {
        let state = environment["XDG_STATE_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? environment["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true).appending(path: ".local/state") }
        guard let file = state?.appending(path: "opencode/service.json"),
              let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let address = object["url"] as? String, let url = URL(string: address),
              url.scheme == "http", url.host() == "127.0.0.1", url.port != nil, url.user == nil,
              ["", "/"].contains(url.path()), url.query() == nil, url.fragment() == nil,
              let password = object["password"] as? String, !password.isEmpty,
              let pid = object["pid"] as? Int, (1 ... Int(Int32.max)).contains(pid), kill(pid_t(pid), 0) == 0
        else { return nil }
        return Service(url: url, password: password)
    }

    /// A session ID that may stand in a route: `ses_` and only ASCII letters, digits and `_`.
    static func usableSessionID(_ sessionID: String) -> Bool {
        sessionID.hasPrefix("ses_") && sessionID.count > 4
            && sessionID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// A JSON POST of `body` to `path` (relative, e.g. `api/session/<id>/prompt`) on the service.
    static func post(path: String, body: Data, service: Service, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(
            url: service.url.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout,
        )
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let credentials = Data("opencode:\(service.password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Blocking. One request on its own ephemeral session: no cookies, cache, stored credentials, proxy or
    /// redirect. The wait is bounded by `timeout`; a call still open then is cancelled and counts as no
    /// answer. `protocols` replaces the URL loading for tests only.
    static func send(
        _ request: URLRequest, timeout: TimeInterval, protocols: [AnyClass]? = nil,
    ) -> (status: Int, data: Data)? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [kCFNetworkProxiesHTTPEnable as String: false]
        if let protocols {
            configuration.protocolClasses = protocols
        }
        let session = URLSession(configuration: configuration, delegate: RefusingRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let result = OSAllocatedUnfairLock<(status: Int, data: Data)?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, _ in
            if let response = response as? HTTPURLResponse {
                result.withLock { $0 = (response.statusCode, data ?? Data()) }
            }
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return result.withLock { $0 }
    }
}

/// A redirect would carry the service password to another address; the client never follows one.
private final class RefusingRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
    ) async -> URLRequest? {
        nil
    }
}
