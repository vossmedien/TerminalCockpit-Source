import Foundation
import LocalAuthentication
import os
import Security

/// Supplies the GitHub token. Injected so tests never touch the keychain.
public protocol BoardTokenSource: Sendable {
    func token() async throws -> String
}

/// Reads the token from the data protection keychain without any dialog and with a deadline (a keychain
/// read must never block the cockpit, see `JevCredentialStore`). Never read from environment variables;
/// the user's private token file is only adopted into the keychain once (`BoardTokenFile.swift`).
public struct KeychainBoardTokenSource: BoardTokenSource {
    public static let defaultService = "de.exampleorg.TerminalCockpit.github-board"

    private let service: String
    private let account: String
    private let deadline: DispatchTimeInterval

    public init(
        service: String = defaultService, account: String = "github-board-token",
        deadline: DispatchTimeInterval = .seconds(2),
    ) {
        self.service = service
        self.account = account
        self.deadline = deadline
    }

    public func token() async throws -> String {
        let query = lookupQuery()
        return try await withCheckedThrowingContinuation { continuation in
            let finished = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Result<String, GitHubBoardError>) -> Void = { result in
                let first = finished.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first {
                    continuation.resume(with: result)
                }
            }
            DispatchQueue.global(qos: .utility).async {
                var result: AnyObject?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                if status == errSecSuccess, let data = result as? Data,
                   let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    finish(.success(text))
                } else {
                    finish(.failure(.tokenUnavailable))
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + deadline) {
                finish(.failure(.tokenUnavailable))
            }
        }
    }

    /// The item's identity in the data protection keychain.
    func itemQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private func lookupQuery() -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = itemQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        return query
    }
}
