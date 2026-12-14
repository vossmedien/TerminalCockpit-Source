import Foundation
import LocalAuthentication
import Security
import VoiceInputFeature

/// The Soniox API key in the login keychain; only this app reads it.
@MainActor
public final class SonioxCredentialStore: VoiceCloudCredentialStoring {
    private let service: String
    private let account = "api-key"
    private let operations: Operations

    public init(service: String = "de.exampleorg.TerminalCockpit.voice.soniox") {
        self.service = service
        operations = Operations()
    }

    init(service: String, operations: Operations) {
        self.service = service
        self.operations = operations
    }

    public var hasKey: Bool {
        (try? isConfigured()) == true
    }

    /// Opening an account or settings view checks attributes only, without decrypting the key.
    public nonisolated func isConfigured() throws -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        let status = operations.copyAttributes(query as CFDictionary)
        if status == errSecItemNotFound {
            return false
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return true
    }

    public nonisolated func save(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw KeychainError(status: errSecParam) }
        let value: [String: Any] = [kSecValueData as String: Data(trimmed.utf8)]
        let updated = operations.update(noninteractiveQuery as CFDictionary, value as CFDictionary)
        if updated == errSecSuccess {
            return
        }
        guard updated == errSecItemNotFound else { throw KeychainError(status: updated) }
        var query = noninteractiveQuery
        query[kSecValueData as String] = Data(trimmed.utf8)
        let added = operations.add(query as CFDictionary)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
    }

    public func remove() {
        try? removeExplicitly()
    }

    public nonisolated func removeExplicitly() throws {
        let status = operations.delete(noninteractiveQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private nonisolated var noninteractiveQuery: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = baseQuery
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

    func key() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated struct Operations: Sendable {
        var copyAttributes: @Sendable (CFDictionary) -> OSStatus = { SecItemCopyMatching($0, nil) }
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
        var add: @Sendable (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
        var delete: @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    }

    public nonisolated struct KeychainError: Error, CustomNSError, Sendable {
        public let status: OSStatus
        public static var errorDomain: String {
            "SonioxCredentialStore"
        }

        public var errorCode: Int {
            Int(status)
        }
    }

    private nonisolated var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

public extension SonioxCredentialStore {
    /// "Status prüfen": the HTTP status of one authenticated read of Soniox's REST API, `GET
    /// https://api.soniox.com/v1/models` with `Authorization: Bearer <key>` (200, or 401 for a missing or
    /// invalid key; soniox.com/docs/api-reference/stt/get_models). `nil` when no key is stored. The key
    /// is read without user interaction, off the main thread, and goes to Soniox's host only; the
    /// caller bounds the whole check with a deadline.
    nonisolated func onlineStatus() async throws -> Int? {
        let key = try await Task.detached { [self] () throws -> String? in
            var query = noninteractiveQuery
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound {
                return nil
            }
            guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
            return String(data: data, encoding: .utf8)
        }.value
        guard let key, let url = URL(string: "https://api.soniox.com/v1/models") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: SonioxNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode
    }
}

/// The key-bearing check never follows a redirect to another host.
private final class SonioxNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        completionHandler(nil)
    }
}
