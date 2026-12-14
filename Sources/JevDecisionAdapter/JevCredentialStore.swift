import Foundation
import LocalAuthentication
import os
import Security

/// The OpenRouter key for Jev in the data protection keychain. It is adopted once from the local key file
/// the user placed under `~/.config/vossmedien/openrouter/api-key` (0600 in a 0700 folder). The key never
/// enters the repository, logs or history.
///
/// The data protection keychain belongs to the app (team + bundle) across builds and never raises a dialog.
/// The legacy file keychain binds an item's ACL to the build that wrote it: build 1714 got
/// errSecInteractionNotAllowed for the key saved by its predecessor and every decision failed with
/// `missingKey` (26.10.2026). A legacy item is therefore neither read nor deleted; the key is entered once
/// again or adopted from that file. The older `~/.config/terminal-cockpit/openrouter.key` is no longer read
/// (it holds a revoked key). The explicit-choice flag has its own `.dataProtection` key, so the flag the legacy
/// keychain set cannot block the one-time adoption. Same approach as `ProviderBudgetKeychain`.
public struct JevCredentialStore: Sendable {
    public static let defaultKeyFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/vossmedien/openrouter/api-key")

    private let service: String
    private let account = "openrouter-api-key"
    private let defaultsSuiteName: String?
    private let operations: Operations
    private var defaults: UserDefaults {
        defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    public static let defaultService = "de.exampleorg.TerminalCockpit.jev.openrouter"

    public init(
        service: String = JevCredentialStore.defaultService, defaultsSuiteName: String? = nil,
    ) {
        self.service = service
        self.defaultsSuiteName = defaultsSuiteName
        operations = Operations()
    }

    init(service: String, defaultsSuiteName: String, operations: Operations) {
        self.service = service
        self.defaultsSuiteName = defaultsSuiteName
        self.operations = operations
    }

    public var hasKey: Bool {
        presenceStatus == errSecSuccess
    }

    /// Presence only. Access failures are not reported as a missing/configured=false key.
    public func isConfigured() throws -> Bool {
        let status = presenceStatus
        if status == errSecItemNotFound {
            return false
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return true
    }

    var hasExplicitCredentialChoice: Bool {
        defaults.bool(forKey: "cockpit.credential.explicit." + service + ".dataProtection")
    }

    /// Decisions and usage share the same keychain-first, explicit-choice selection.
    public func key() -> String? {
        usageKey()
    }

    func storedKey() -> String? {
        if case let .key(key) = storedOutcome() {
            return key
        }
        return nil
    }

    func storedOutcome() -> JevCredentialOutcome {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        // The SDK deprecates `kSecUseAuthenticationUIFail` in favour of this context.
        let (status, data) = operations.copyData(query as CFDictionary)
        if status == errSecItemNotFound {
            return .missing
        }
        guard status == errSecSuccess else { return .unavailable }
        guard let data, let key = String(data: data, encoding: .utf8),
              Self.isPlausible(key) else { return .missing }
        return .key(key)
    }

    private var presenceStatus: OSStatus {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        // Checking attributes never needs to decrypt the protected secret.
        return operations.copyAttributes(query as CFDictionary)
    }

    public func save(_ key: String) throws {
        try save(key, recordsExplicitChoice: true)
        noteChange()
    }

    private func save(_ key: String, recordsExplicitChoice: Bool) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPlausible(trimmed) else { throw DecisionKeyError.invalidKey }
        let value: [String: Any] = [kSecValueData as String: Data(trimmed.utf8)]
        let updated = operations.update(noninteractiveQuery as CFDictionary, value as CFDictionary)
        if updated == errSecSuccess {
            if recordsExplicitChoice {
                markExplicitChoice()
            }
            return
        }
        guard updated == errSecItemNotFound else { throw KeychainError(status: updated) }
        var query = noninteractiveQuery
        query[kSecValueData as String] = Data(trimmed.utf8)
        let added = operations.add(query as CFDictionary)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        if recordsExplicitChoice {
            markExplicitChoice()
        }
    }

    public func remove() {
        _ = operations.delete(noninteractiveQuery as CFDictionary)
        noteChange()
    }

    /// An explicit account-dialog removal disables the retained key-file fallback/adoption.
    public func removeExplicitly() throws {
        let status = operations.delete(noninteractiveQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
        markExplicitChoice()
        noteChange()
    }

    private func markExplicitChoice() {
        defaults.set(true, forKey: "cockpit.credential.explicit." + service + ".dataProtection")
    }

    /// Adopts the key file once when the keychain holds no key yet. Returns whether a key is available.
    /// Runs off the main thread; callers invoke it from a detached task.
    @discardableResult
    public func adoptKeyFileIfNeeded(at url: URL = Self.defaultKeyFile) -> Bool {
        guard !hasExplicitCredentialChoice else { return hasKey }
        let existing = presenceStatus
        if existing == errSecSuccess {
            return true
        }
        // A locked or protected entry is not missing. Startup must neither wait for a
        // system dialog nor replace an existing credential merely because it cannot read it.
        guard existing == errSecItemNotFound else { return false }
        // Same descriptor checks as the usage fallback: no symlink, own regular file, owner-only, plausible.
        guard let text = Self.privateFileKey(at: url), !hasExplicitCredentialChoice else { return false }
        // Add only, never update: a duplicate means the account dialog saved a key meanwhile, which wins.
        var query = noninteractiveQuery
        query[kSecValueData as String] = Data(text.utf8)
        let added = operations.add(query as CFDictionary)
        if added == errSecDuplicateItem {
            return true
        }
        guard added == errSecSuccess else { return false }
        noteChange()
        Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "jev")
            .notice("jev key adopted from the user store")
        return true
    }

    /// Process-wide change counter per service: every successful save/remove/adoption bumps it so
    /// long-lived `JevCredentialReader`s drop a cached key that predates the change.
    private static let changeCounts = OSAllocatedUnfairLock(initialState: [String: Int]())

    static func changeGeneration(service: String = defaultService) -> Int {
        changeCounts.withLock { $0[service, default: 0] }
    }

    func noteChange() {
        Self.changeCounts.withLock { $0[service, default: 0] += 1 }
    }

    static func isPlausible(_ key: String) -> Bool {
        key.count > 8 && key.count <= 512 && key.unicodeScalars.allSatisfy { (33 ... 126).contains($0.value) }
    }

    private var noninteractiveQuery: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = baseQuery
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

    struct Operations: Sendable {
        var copyAttributes: @Sendable (CFDictionary) -> OSStatus = { SecItemCopyMatching($0, nil) }
        var copyData: @Sendable (CFDictionary) -> (OSStatus, Data?) = {
            var result: AnyObject?
            let status = SecItemCopyMatching($0, &result)
            return (status, result as? Data)
        }

        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
        var add: @Sendable (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
        var delete: @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    }

    public struct KeychainError: Error, CustomNSError, Sendable {
        public let status: OSStatus
        public static var errorDomain: String {
            "JevCredentialStore"
        }

        public var errorCode: Int {
            Int(status)
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

public enum DecisionKeyError: Error, Equatable, Sendable {
    case invalidKey
    case keychain
}
