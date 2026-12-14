import Foundation
import LocalAuthentication
import Security

/// The keychain calls behind `CockpitSecretStore`, one generic password per account. Blocking; only
/// the store's queue calls them. Tests pass their own closures.
public struct CockpitSecretKeychain: Sendable {
    public var read: @Sendable (_ account: String) -> (OSStatus, Data?)
    public var write: @Sendable (_ account: String, _ data: Data) -> OSStatus
    public var delete: @Sendable (_ account: String) -> OSStatus

    public init(
        read: @escaping @Sendable (String) -> (OSStatus, Data?),
        write: @escaping @Sendable (String, Data) -> OSStatus,
        delete: @escaping @Sendable (String) -> OSStatus,
    ) {
        self.read = read
        self.write = write
        self.delete = delete
    }

    /// Only the data protection keychain, never the login keychain: no password dialog, and a
    /// query may not ask for any interaction. Items stay on this Mac (no iCloud sync).
    public static func dataProtection(service: String = "de.exampleorg.TerminalCockpit.secrets") -> Self {
        @Sendable func query(_ account: String) -> [String: Any] {
            let context = LAContext()
            context.interactionNotAllowed = true
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrSynchronizable as String: false,
                kSecUseAuthenticationContext as String: context,
            ]
        }
        return Self(
            read: { account in
                var request = query(account)
                request[kSecReturnData as String] = true
                request[kSecMatchLimit as String] = kSecMatchLimitOne
                var item: CFTypeRef?
                let status = SecItemCopyMatching(request as CFDictionary, &item)
                return (status, item as? Data)
            },
            write: { account, data in
                let updated = SecItemUpdate(
                    query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary,
                )
                guard updated == errSecItemNotFound else { return updated }
                var attributes = query(account)
                attributes[kSecValueData as String] = data
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                return SecItemAdd(attributes as CFDictionary, nil)
            },
            delete: { account in SecItemDelete(query(account) as CFDictionary) },
        )
    }

    /// A keychain in memory: for tests and for processes that are not the app.
    public static func memory() -> Self {
        let items = Items()
        return Self(
            read: { account in items.read(account) },
            write: { account, data in items.write(account, data) },
            delete: { account in items.delete(account) },
        )
    }

    func lookup(_ account: String) -> CockpitSecretStore.Lookup {
        let (status, data) = read(account)
        switch status {
        case errSecSuccess: return data.map(CockpitSecretStore.Lookup.value) ?? .unavailable
        case errSecItemNotFound: return .absent
        default:
            CockpitSecretStore.logger.error("\(account, privacy: .public) unreadable: \(status)")
            return .unavailable
        }
    }

    private final class Items: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Data] = [:]

        func read(_ account: String) -> (OSStatus, Data?) {
            lock.withLock { values[account].map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil) }
        }

        func write(_ account: String, _ data: Data) -> OSStatus {
            lock.withLock { values[account] = data }
            return errSecSuccess
        }

        func delete(_ account: String) -> OSStatus {
            lock.withLock { values.removeValue(forKey: account) } == nil ? errSecItemNotFound : errSecSuccess
        }
    }
}

/// The load lab's throwaway control token (TC#429): the ad-hoc signed lab copy reaches no keychain. Who may
/// read it decides the caller (`CockpitBoardAcceptance.controlTokenFile`), never this reader.
public enum CockpitLabTokenFile {
    /// Only the user's own regular file without access for others, holding exactly one 32-byte hex token.
    public static func token(at file: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? Int == Int(getuid()),
              attributes[.posixPermissions] as? Int == 0o600,
              let token = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .newlines),
              token.utf8.count == 64, token.allSatisfy(\.isHexDigit)
        else { return nil }
        return token
    }
}
