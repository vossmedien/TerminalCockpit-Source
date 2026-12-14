import Foundation

/// The OpenAI live models the stored key may use. Only `gpt-live*` models speak the
/// `session.start` protocol of the voice conversation, so other models are not offered. The list
/// is refreshed with the key the conversation already read, at most every six hours, and kept in
/// the user defaults: showing the choice never touches the keychain.
public enum OpenAILiveModelCatalog {
    public static let selectionKey = "voice.openai.model"
    public static let defaultModel = "gpt-live-1"
    static let listKey = "voice.openai.models"
    static let attemptKey = "voice.openai.models.attempted"
    static let maxAge: TimeInterval = 6 * 3600
    private static let maximumResponseBytes = 1024 * 1024

    /// The chosen model; an empty value falls back to the default.
    public static func selectedModel(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: selectionKey).flatMap { $0.isEmpty ? nil : $0 } ?? defaultModel
    }

    /// The models of the last successful refresh.
    public static func cached(defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: listKey) ?? []
    }

    /// One attempt per `maxAge`, successful or not, so a failing key never causes a retry storm.
    static func refreshIfStale(key: String, defaults: UserDefaults = .standard, now: Date = Date()) async {
        if let attempted = defaults.object(forKey: attemptKey) as? Date, now.timeIntervalSince(attempted) < maxAge {
            return
        }
        defaults.set(now, forKey: attemptKey)
        guard let models = try? await fetch(key: key) else { return }
        defaults.set(models, forKey: listKey)
    }

    /// Ephemeral, without caches, cookies, stored credentials or redirects: the key goes to
    /// OpenAI's host and nowhere else.
    static func fetch(key: String) async throws -> [String] {
        let (data, status) = try await modelsResponse(key: key)
        guard status == 200, data.count <= maximumResponseBytes, let models = liveModels(in: data)
        else { throw URLError(.badServerResponse) }
        return models
    }

    /// "Status prüfen" of the voice key: the HTTP status of the same `/v1/models` read (200, or 401 for
    /// a rejected key); `nil` when no key is stored or provided by the start environment.
    public static func onlineStatus() async throws -> Int? {
        guard let key = try await OpenAILiveCredential.read() else { return nil }
        return try await modelsResponse(key: key).status
    }

    private static func modelsResponse(key: String) async throws -> (data: Data, status: Int) {
        guard let endpoint = URL(string: "https://api.openai.com/v1/models") else { throw URLError(.badURL) }
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 15
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void,
        ) {
            completionHandler(nil)
        }
    }

    /// The `gpt-live*` IDs of a `/v1/models` answer, sorted.
    static func liveModels(in data: Data) -> [String]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["data"] as? [[String: Any]]
        else { return nil }
        let ids = entries.compactMap { $0["id"] as? String }
            .filter { $0.hasPrefix("gpt-live") && $0.count <= 64 && !$0.contains(where: \.isWhitespace) }
        return Array(Set(ids)).sorted()
    }
}
