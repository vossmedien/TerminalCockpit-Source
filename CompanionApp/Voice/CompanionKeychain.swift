import Foundation
import Security

/// Optional third-party keys, stored only in this device's keychain ("this device only"), never
/// synced, never mirrored to the Mac or CloudKit, never logged.
enum CompanionKeychain {
    enum Item: String, CaseIterable {
        case openAI = "companion.key.openai"
    }

    static func read(_ item: Item) -> String? {
        var query = base(item)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func write(_ value: String, for item: Item) -> Bool {
        delete(item)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        var query = base(item)
        query[kSecValueData as String] = Data(trimmed.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ item: Item) {
        SecItemDelete(base(item) as CFDictionary)
    }

    private static func base(_ item: Item) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "de.exampleorg.TerminalCockpit.Companion",
            kSecAttrAccount as String: item.rawValue,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
