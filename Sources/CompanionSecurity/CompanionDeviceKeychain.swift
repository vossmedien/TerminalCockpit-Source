import CryptoKit
import Foundation
import LocalAuthentication
import Security
import Synchronization

/// Device-only, non-synchronizing Keychain. Private slots stay private; only the incoming capability is shared.
/// No keys are created by initialization, reading, or failed access.
public struct CompanionDeviceKeychain: CompanionDeviceSecretStoring {
    private let service = "de.exampleorg.TerminalCockpit.companion-security.v1"

    public init() {}

    /// Checks every account in this service without reading secrets or permitting authentication UI.
    /// Requires composition to serialize namespace writers with fresh-installation bootstrap.
    public func isNamespaceEmpty() throws -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        // No account/accessibility filter or skip-on-auth: orphaned and inaccessible items block creation.
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecItemNotFound: return true
        case errSecSuccess: return false
        default: throw CompanionSecurityFailure.keyUnavailable
        }
    }

    /// Found secrets stay readable from memory for `cacheLifetime`: every channel check reads the
    /// installation identity, which cost ~30 Keychain round trips per second (17.10.2026). Writes and
    /// removals here drop the slot at once; only this app writes these items, so the lifetime only
    /// bounds a change made outside it (30 s still cost ~2 reads a minute, 1749).
    /// Missing items and failures are never cached.
    static let cacheLifetime: Duration = .seconds(10 * 60)
    private static let cache = Mutex<(
        generation: UInt64,
        entries: [String: (bytes: Data, at: ContinuousClock.Instant)]
    )>(
        (0, [:]),
    )

    public func read(_ slot: CompanionDeviceSecretSlot) throws -> Data? {
        let now = ContinuousClock.now
        let (cached, generation) = Self.cache.withLock { ($0.entries[slot.account], $0.generation) }
        if let cached, now - cached.at < Self.cacheLifetime {
            return cached.bytes
        }
        guard let bytes = try readFromKeychain(slot) else { return nil }
        // A write or removal during this read wins: its newer state is read again next time.
        Self.cache.withLock { state in
            if state.generation == generation {
                state.entries[slot.account] = (bytes, now)
            }
        }
        return bytes
    }

    private func readFromKeychain(_ slot: CompanionDeviceSecretSlot) throws -> Data? {
        var query = base(slot)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let bytes = result as? Data else {
            throw CompanionSecurityFailure.keyUnavailable
        }
        try slot.validate(bytes)
        return bytes
    }

    public func insert(_ data: Data, in slot: CompanionDeviceSecretSlot) throws {
        try slot.validate(data)
        Self.forget(slot)
        var query = base(slot)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecValueData as String] = data
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard let existing = try read(slot),
                  SHA256.hash(data: existing) == SHA256.hash(data: data) else {
                throw CompanionSecurityFailure.keyConflict
            }
            return
        }
        guard status == errSecSuccess else { throw CompanionSecurityFailure.keyUnavailable }
    }

    public func remove(_ slot: CompanionDeviceSecretSlot) throws {
        Self.forget(slot)
        let status = SecItemDelete(base(slot) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CompanionSecurityFailure.keyUnavailable
        }
    }

    /// Explicit recovery for a namespace whose installation/agreement items survived without their
    /// marker or registry. Only a user-started fresh pairing may call this; never normal reads.
    public func removeAll() throws {
        Self.cache.withLock {
            $0.entries.removeAll()
            $0.generation &+= 1
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecUseDataProtectionKeychain as String: true,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CompanionSecurityFailure.keyUnavailable
        }
    }

    /// Only confirmed app authority invokes this under the installation bootstrap lock.
    /// No secret is copied to an AppGroup file. Surviving foreign installation/epoch material is not adopted.
    public func publishNotificationReadCapability(_ bytes: Data, accessGroup: String) throws {
        let next = try CompanionNotificationReadCapability.Material(bytes)
        if let previous = try notificationReadCapability(accessGroup: accessGroup) {
            try next.validateSuccessor(of: CompanionNotificationReadCapability.Material(previous))
            let status = SecItemUpdate(
                notificationBase(accessGroup) as CFDictionary,
                [kSecValueData as String: bytes] as CFDictionary,
            )
            guard status == errSecSuccess else { throw CompanionSecurityFailure.keyUnavailable }
        } else {
            var query = notificationBase(accessGroup)
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            query[kSecValueData as String] = bytes
            let status = SecItemAdd(query as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw status == errSecDuplicateItem
                    ? CompanionSecurityFailure.keyConflict : CompanionSecurityFailure.keyUnavailable
            }
        }
    }

    /// Explicit shared group and distinct account: never reads identity/agreement/outgoing channel slots.
    /// Namespace inventory above deliberately has no account or access-group filter, including this item.
    public func notificationReadCapability(accessGroup: String) throws -> Data? {
        var query = notificationBase(accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let bytes = result as? Data else {
            throw CompanionSecurityFailure.keyUnavailable
        }
        _ = try CompanionNotificationReadCapability.Material(bytes)
        return bytes
    }

    private func notificationBase(_ accessGroup: String) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "notification-read.v1",
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    private static func forget(_ slot: CompanionDeviceSecretSlot) {
        cache.withLock { state in
            state.generation &+= 1
            state.entries[slot.account] = nil
        }
    }

    private func base(_ slot: CompanionDeviceSecretSlot) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: slot.account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}
