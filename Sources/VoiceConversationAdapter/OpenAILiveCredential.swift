import Foundation
import LocalAuthentication
import Security
import VoiceConversationFeature

/// Personal BYOK only. Each device owns its key; it is never mirrored through Companion.
public enum OpenAILiveCredential {
    private static let service = "de.exampleorg.TerminalCockpit.voice.openai"
    private static let access = VoiceCredentialAccess()

    public static func read() async throws -> String? {
        try Task.checkCancellation()
        if let value = environmentKey {
            return value
        }
        let result = try await access.perform { _ in
            var attributes = noninteractiveQuery
            attributes[kSecReturnData] = true
            attributes[kSecMatchLimit] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(attributes as CFDictionary, &result)
            if status == errSecItemNotFound {
                return .key(nil)
            }
            guard status == errSecSuccess, let data = result as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                throw VoiceConversationFailure.credentialUnavailable
            }
            return .key(value)
        }
        guard case let .key(value) = result else { throw VoiceConversationFailure.credentialUnavailable }
        return value
    }

    /// Presence only: opening a settings or conversation view never decrypts the secret.
    public static func isConfigured() async throws -> Bool {
        try Task.checkCancellation()
        if environmentKey != nil {
            return true
        }
        let result = try await access.perform { _ in
            var attributes = noninteractiveQuery
            attributes[kSecReturnAttributes] = true
            attributes[kSecMatchLimit] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(attributes as CFDictionary, &result)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw VoiceConversationFailure.credentialUnavailable
            }
            return .flag(status == errSecSuccess)
        }
        guard case let .flag(value) = result else { throw VoiceConversationFailure.credentialUnavailable }
        return value
    }

    /// A timed-out/cancelled write may still finish in Security.framework. Callers must show
    /// an unconfirmed result and re-check; they must not automatically retry the mutation.
    public static func save(_ value: String) async throws -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("sk-"), value.count > 20, value.count < 512,
              !value.contains(where: \.isWhitespace) else { return false }
        let result = try await access.perform { checkCancellation in
            let data = Data(value.utf8)
            let update = SecItemUpdate(noninteractiveQuery as CFDictionary, [kSecValueData: data] as CFDictionary)
            if update == errSecSuccess {
                return .flag(true)
            }
            guard update == errSecItemNotFound else { throw VoiceConversationFailure.credentialUnavailable }
            try checkCancellation()
            var attributes = noninteractiveQuery
            attributes[kSecValueData] = data
            attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
                throw VoiceConversationFailure.credentialUnavailable
            }
            return .flag(true)
        }
        guard case let .flag(value) = result else { throw VoiceConversationFailure.credentialUnavailable }
        return value
    }

    public static func remove() async throws -> Bool {
        let result = try await access.perform { _ in
            let status = SecItemDelete(noninteractiveQuery as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw VoiceConversationFailure.credentialUnavailable
            }
            return .flag(true)
        }
        guard case let .flag(value) = result else { throw VoiceConversationFailure.credentialUnavailable }
        return value
    }

    private static var environmentKey: String? {
        guard let value = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !value.isEmpty else { return nil }
        return value
    }

    private static var noninteractiveQuery: [CFString: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: "api-key",
            kSecAttrSynchronizable: false,
            kSecUseAuthenticationContext: context,
        ]
    }
}
