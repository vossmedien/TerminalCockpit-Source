import Darwin
import Foundation
import LocalAuthentication
import Security

/// Local credential storage for Codex's native command-backed provider authentication.
/// The signed app writes the item and its headless entry point reads it for Codex.
public enum CodexProviderCredential {
    /// The usage refresh asks every 30 s; a five-minute cache keeps the keychain quiet and is
    /// invalidated by every create or remove.
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [String: (data: Data, expires: Date)] = [:]
    private static let cacheLifetime: TimeInterval = 300

    private static func cacheID(_ profileID: UUID, provider: Provider) -> String {
        provider.service + "|" + profileID.uuidString
    }

    private static func invalidate(_ profileID: UUID, provider: Provider) {
        _ = cacheLock.withLock { cache.removeValue(forKey: cacheID(profileID, provider: provider)) }
    }

    /// Only the short-lived credential command uses the OS account home for Keychain discovery.
    /// Resolve it without trusting the isolated HOME inherited from the Codex app-server.
    public static func commandHomeDirectory() throws -> String {
        guard let directory = getpwuid(getuid())?.pointee.pw_dir else {
            throw CodexProviderSetupError.credentialUnavailable
        }
        let home = String(cString: directory)
        guard home.hasPrefix("/") else {
            throw CodexProviderSetupError.credentialUnavailable
        }
        return home
    }

    private enum Provider {
        case deepSeek
        case xAI

        var service: String {
            switch self {
            case .deepSeek: "de.exampleorg.TerminalCockpit.DeepSeek"
            case .xAI: "de.exampleorg.TerminalCockpit.xAI"
            }
        }

        var label: String {
            switch self {
            case .deepSeek: "DeepSeek"
            case .xAI: "xAI"
            }
        }

        func accepts(_ key: String) -> Bool {
            switch self {
            case .deepSeek: key.hasPrefix("sk-")
            case .xAI: key.hasPrefix("xai-")
            }
        }
    }

    public static func create(_ key: String, profileID: UUID) throws {
        try create(key, profileID: profileID, provider: .deepSeek)
    }

    public static func createXAI(_ key: String, profileID: UUID) throws {
        try create(key, profileID: profileID, provider: .xAI)
    }

    private static func create(_ key: String, profileID: UUID, provider: Provider) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider.accepts(key), key.count > 8, key.count <= 512,
              key.unicodeScalars.allSatisfy({ (33 ... 126).contains($0.value) }) else {
            throw CodexProviderSetupError.invalidKey
        }
        var attributes = query(profileID, provider: provider)
        attributes[kSecValueData] = Data(key.utf8)
        attributes[kSecAttrLabel] = "Terminal Cockpit · \(provider.label) · \(profileID.uuidString)"
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw CodexProviderSetupError.credentialStorage
        }
        invalidate(profileID, provider: provider)
    }

    public static func read(profileID: UUID) throws -> Data {
        try read(profileID: profileID, provider: .deepSeek)
    }

    public static func readXAI(profileID: UUID) throws -> Data {
        try read(profileID: profileID, provider: .xAI)
    }

    private static func read(profileID: UUID, provider: Provider) throws -> Data {
        let id = cacheID(profileID, provider: provider)
        if let cached = cacheLock.withLock({ cache[id] }), cached.expires > Date() {
            return cached.data
        }
        var attributes = query(profileID, provider: provider)
        attributes[kSecReturnData] = true
        attributes[kSecMatchLimit] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        attributes[kSecUseAuthenticationContext] = context
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, !data.isEmpty else {
            throw CodexProviderSetupError.credentialUnavailable
        }
        cacheLock.withLock { cache[id] = (data, Date().addingTimeInterval(cacheLifetime)) }
        return data
    }

    public static func remove(profileID: UUID) throws {
        try remove(profileID: profileID, provider: .deepSeek)
    }

    public static func removeXAI(profileID: UUID) throws {
        try remove(profileID: profileID, provider: .xAI)
    }

    private static func remove(profileID: UUID, provider: Provider) throws {
        let result = SecItemDelete(query(profileID, provider: provider) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            throw CodexProviderSetupError.credentialStorage
        }
        invalidate(profileID, provider: provider)
    }

    private static func query(_ profileID: UUID, provider: Provider) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: provider.service,
            kSecAttrAccount: profileID.uuidString,
        ]
    }
}

public enum CodexProviderSetupError: LocalizedError, Sendable {
    case invalidKey
    case credentialStorage
    case credentialUnavailable
    case profileNotEmpty
    case catalogUnavailable
    case helperUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidKey:
            String(localized: "Bitte einen gültigen DeepSeek-API-Schlüssel ohne Leerzeichen eingeben.", bundle: .main)
        case .credentialStorage:
            String(localized: "Der Anbieterschlüssel konnte nicht im Schlüsselbund gespeichert werden.", bundle: .main)
        case .credentialUnavailable:
            String(localized: "Der Anbieterschlüssel ist im Schlüsselbund nicht verfügbar.", bundle: .main)
        case .profileNotEmpty:
            String(localized: "Die Anbieter-Einrichtung benötigt ein neues, leeres Profil.", bundle: .main)
        case .catalogUnavailable:
            String(localized: "Der mitgelieferte DeepSeek-Modellkatalog fehlt.", bundle: .main)
        case .helperUnavailable:
            String(localized: "Der signierte Zugangsdaten-Helfer der App ist nicht verfügbar.", bundle: .main)
        }
    }
}
