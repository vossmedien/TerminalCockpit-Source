import CoreDomain
import Foundation
import ReleaseChannelFeature

/// How "Status prüfen" asks the provider whether the stored key works. `usage` reads the usage or
/// balance source of `usageAccountID`, which uses this very key; `httpStatus` answers the HTTP status
/// of one authenticated read (nil: no key stored); `unavailable` leaves the keychain presence.
public enum ProviderKeyOnlineCheck {
    case unavailable
    case usage
    case httpStatus(@Sendable () async throws -> Int?)
}

/// Composed credential capabilities for the central account dialog. Secrets are transient input;
/// configured checks report presence only and never return the stored key. A false save/remove
/// result is unconfirmed, not success, and must not be retried automatically.
@MainActor
public struct ProviderKeyEntry: Identifiable {
    public let id: String
    public let providerID: String
    public let providerTitle: String
    public let title: String
    public let placeholder: String
    public let usageAccountID: AccountID?
    public let isConfigured: @MainActor () async throws -> Bool
    public let save: @MainActor (String) async throws -> Bool
    public let remove: @MainActor () async throws -> Bool
    public let isExternallyManaged: @MainActor () -> Bool
    public let onlineCheck: ProviderKeyOnlineCheck

    public init(
        id: String, providerID: String, providerTitle: String, title: String, placeholder: String,
        usageAccountID: AccountID? = nil,
        isConfigured: @escaping @MainActor () async throws -> Bool,
        saveConfirmed: @escaping @MainActor (String) async throws -> Bool,
        removeConfirmed: @escaping @MainActor () async throws -> Bool,
        isExternallyManaged: @escaping @MainActor () -> Bool = { false },
        onlineCheck: ProviderKeyOnlineCheck = .unavailable,
    ) {
        self.id = id
        self.providerID = providerID
        self.providerTitle = providerTitle
        self.title = title
        self.placeholder = placeholder
        self.usageAccountID = usageAccountID
        self.isConfigured = isConfigured
        save = { value in
            let confirmed = try await saveConfirmed(value)
            if confirmed, let usageAccountID {
                CockpitProviderBudgetRefresh.changed(usageAccountID)
            }
            return confirmed
        }
        remove = {
            let confirmed = try await removeConfirmed()
            if confirmed, let usageAccountID {
                CockpitProviderBudgetRefresh.changed(usageAccountID)
            }
            return confirmed
        }
        self.isExternallyManaged = isExternallyManaged
        self.onlineCheck = onlineCheck
    }

    public func changed() {
        if let usageAccountID {
            CockpitProviderBudgetRefresh.changed(usageAccountID)
        }
    }
}

/// The existing composition list, now consumed only by account management.
@MainActor
public enum CockpitProviderKeys {
    public static var entries: [ProviderKeyEntry] = []
}
