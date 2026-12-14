import CoreDomain
import Foundation

/// One OpenCode account the user configured. The identity is the only thing persisted here; the
/// account's home, login, sessions and services live in `Accounts/<id>/OpenCodeHome`.
public struct OpenCodeAccountIdentity: Codable, Equatable, Identifiable, Sendable {
    public let id: AccountID
    public var alias: String
    /// The share kept back from automatic work, like a Claude or Codex account's reserve.
    public var workReservePercent: Int?

    public init(id: AccountID = AccountID(), alias: String, workReservePercent: Int? = nil) {
        self.id = id
        self.alias = alias
        self.workReservePercent = workReservePercent
    }
}

/// The one stored list of OpenCode accounts. Every account is one the user added: there is no
/// built-in account any more, so the list may be empty (ADR 0039, Nachtrag 3.11.2026). Reading is
/// synchronous and cheap; the app's controller mirrors the list for the UI.
public enum OpenCodeAccountStore {
    public static let storageKey = "cockpit.opencode.accounts"
    /// Set once the legacy entry was retired or kept (`retireLegacyAccount`).
    public static let legacyRetiredKey = "cockpit.opencode.legacy-account-retired"
    /// `0C0DE000-0000-4000-8000-000000000001`, the account earlier builds put into every list. It is
    /// no longer injected; tiles, receipts and restores bound to it still count as OpenCode.
    public static let legacyAccountID = AccountID(rawValue: UUID(uuid: (
        0x0C, 0x0D, 0xE0, 0x00, 0x00, 0x00, 0x40, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    )))
    /// The name an unlisted OpenCode account (the legacy one) is shown with.
    public static let legacyAccountAlias = "OpenCode"
    /// The name earlier builds stored; still recognised so old receipts and tiles keep resolving.
    public static let legacyFixedAlias = "OpenCode Free"

    /// Exactly the stored accounts, in the user's order. The parsed list is cached against the
    /// stored bytes, so hot paths (`isOpenCodeAccount`) do not decode the same list on every call;
    /// `save` refreshes the cache.
    public static func load(_ defaults: UserDefaults = .standard) -> [OpenCodeAccountIdentity] {
        let now = ContinuousClock.now
        cacheLock.lock()
        // The status pass asked per tile and call site and read the defaults each time (120 s sample of
        // lab build 9003: ~46 samples). In-process writes go through `save`; another process's change
        // shows within `rereadInterval`, the ceiling of this shortcut.
        if defaults === UserDefaults.standard, let cache, let readAt = cache.readAt,
           readAt.duration(to: now) < rereadInterval {
            let accounts = cache.accounts
            cacheLock.unlock()
            return accounts
        }
        cacheLock.unlock()
        let raw = defaults.data(forKey: storageKey)
        cacheLock.lock()
        if let cache, cache.raw == raw {
            Self.cache?.readAt = defaults === UserDefaults.standard ? now : nil
            let accounts = cache.accounts
            cacheLock.unlock()
            return accounts
        }
        cacheLock.unlock()
        let accounts = decoded(raw)
        cacheLock.lock()
        cache = Cache(raw: raw, accounts: accounts, readAt: defaults === UserDefaults.standard ? now : nil)
        cacheLock.unlock()
        return accounts
    }

    static let rereadInterval: Duration = .seconds(1)

    private struct Cache {
        let raw: Data?
        let accounts: [OpenCodeAccountIdentity]
        /// When the standard defaults were last read; nil for any other store, which is read every time.
        var readAt: ContinuousClock.Instant?
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: Cache?

    private static func decoded(_ raw: Data?) -> [OpenCodeAccountIdentity] {
        raw.flatMap { try? JSONDecoder().decode([OpenCodeAccountIdentity].self, from: $0) } ?? []
    }

    public static func save(_ accounts: [OpenCodeAccountIdentity], _ defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        defaults.set(data, forKey: storageKey)
        cacheLock.lock()
        cache = Cache(raw: data, accounts: decoded(data), readAt: defaults === UserDefaults.standard ? .now : nil)
        cacheLock.unlock()
    }

    /// Whether an account ID belongs to OpenCode: every listed account, and the legacy ID, so a tile,
    /// receipt or restore bound to it keeps its provider after the entry was retired.
    public static func isOpenCodeAccount(_ id: AccountID, defaults: UserDefaults = .standard) -> Bool {
        id == legacyAccountID || load(defaults).contains { $0.id == id }
    }

    /// The account a name, UUID or unique UUID prefix refers to, among the listed accounts; nil when
    /// none or several match, so an ambiguous reference never picks one of them.
    public static func account(
        matching reference: String, defaults: UserDefaults = .standard,
    ) -> OpenCodeAccountIdentity? {
        let matches = accounts(matching: reference, defaults: defaults)
        return matches.count == 1 ? matches.first : nil
    }

    /// The shortest ID prefix that names an account: the eight hex digits the Cockpit shows as short ID.
    public static let minimumIDPrefixLength = 8

    /// Every listed account a reference can name: the full UUID alone, else the current alias (aliases
    /// may repeat) or the historical `OpenCode Free` for the legacy account, together with every ID
    /// starting with a prefix of at least `minimumIDPrefixLength` hex digits. More than one is ambiguous.
    public static func accounts(
        matching reference: String, defaults: UserDefaults = .standard,
    ) -> [OpenCodeAccountIdentity] {
        let text = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let accounts = load(defaults)
        guard !text.isEmpty else { return [] }
        if let uuid = UUID(uuidString: text) {
            return accounts.filter { $0.id.rawValue == uuid }
        }
        var named = accounts.filter { $0.alias.caseInsensitiveCompare(text) == .orderedSame }
        if named.isEmpty, text.caseInsensitiveCompare(legacyFixedAlias) == .orderedSame {
            named = accounts.filter { $0.id == legacyAccountID }
        }
        let prefix = text.lowercased()
        guard prefix.count >= minimumIDPrefixLength, prefix.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
            return named
        }
        // An alias that reads like another account's short ID names both, so neither is picked.
        let prefixed = accounts.filter {
            $0.id.rawValue.uuidString.lowercased().hasPrefix(prefix) && !named.map(\.id).contains($0.id)
        }
        return named + prefixed
    }

    public static func alias(of id: AccountID, defaults: UserDefaults = .standard) -> String? {
        load(defaults).first { $0.id == id }?.alias
    }

    /// Retires the entry earlier builds injected, once: it leaves the list unless a tile is still
    /// bound to it (`inUse`); then it stays, or comes back, as an ordinary account the user can
    /// rename and remove. The account's folder stays on disk either way. Returns whether the stored
    /// list changed.
    @discardableResult
    public static func retireLegacyAccount(inUse: Set<AccountID>, defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: legacyRetiredKey) else { return false }
        defer { defaults.set(true, forKey: legacyRetiredKey) }
        let stored = load(defaults)
        let listed = stored.contains { $0.id == legacyAccountID }
        if inUse.contains(legacyAccountID) {
            guard !listed else { return false }
            save([OpenCodeAccountIdentity(id: legacyAccountID, alias: legacyAccountAlias)] + stored, defaults)
            return true
        }
        guard listed else { return false }
        save(stored.filter { $0.id != legacyAccountID }, defaults)
        return true
    }
}
