import CryptoKit
import Foundation
import Security

/// The app side of the per-tile capability: one HMAC key in the data-protection Keychain, one 0600
/// token file per open session, and only the token's hash in the published snapshot. A tile's token
/// names that tile; it cannot act for another one.
@MainActor
public enum SessionCapability {
    static let service = "de.exampleorg.TerminalCockpit.session-capability"
    static let account = "hmac-key"
    private static var cached: (key: Data, keyID: String)?

    public static var keyID: String? {
        current()?.keyID
    }

    /// Writes every open tile's token and returns the published key id, or nil when the Keychain is
    /// unavailable (all helpers then stay `legacy`).
    @discardableResult
    public static func publish(entries: inout [SessionInsightEntry]) -> String? {
        guard let (key, keyID) = current() else {
            for index in entries.indices {
                entries[index].capabilityHash = nil
            }
            return nil
        }
        let directory = SessionCapabilityProof.directory
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        for index in entries.indices {
            let id = entries[index].id
            guard UUID(uuidString: id) != nil else {
                entries[index].capabilityHash = nil
                continue
            }
            let token = SessionCapabilityProof.derive(key: key, keyID: keyID, sessionID: id)
            let url = SessionCapabilityProof.fileURL(forSession: id, directory: directory)
            if (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                != token {
                guard let data = token.data(using: .utf8),
                      (try? data.write(to: url, options: [.atomic])) != nil else {
                    entries[index].capabilityHash = nil
                    continue
                }
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            entries[index].capabilityHash = SessionCapabilityProof.hash(token)
        }
        return keyID
    }

    static func current() -> (key: Data, keyID: String)? {
        if let cached {
            return cached
        }
        if let data = read(), data.count >= 32 {
            let value = (key: data, keyID: SessionCapabilityProof.keyID(for: data))
            cached = value
            return value
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess,
              save(Data(bytes)) else { return nil }
        let value = (key: Data(bytes), keyID: SessionCapabilityProof.keyID(for: Data(bytes)))
        cached = value
        return value
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private static func read() -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func save(_ data: Data) -> Bool {
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess {
            return true
        }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }
}
