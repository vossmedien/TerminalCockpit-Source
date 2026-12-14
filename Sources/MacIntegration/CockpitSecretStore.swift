import Foundation
import os
import Security

/// The app's small secrets in the data protection keychain (TC#87): the user channel secret, the
/// iPhone zone's change token and the hash of the external control token. Before, they lay in the
/// preferences plist; the first load of each moves its old value here once.
///
/// No caller ever waits on the keychain: a load runs on the store's own queue, a reader waits at
/// most its deadline and otherwise gets `.unavailable`, and a synchronous reader only sees what an
/// earlier load already brought (start 1187 hung on a keychain read). Writes go the same queue in
/// order; the cache takes them at once, so a late load never replaces a newer value.
public final class CockpitSecretStore: @unchecked Sendable {
    public struct Item: Hashable, Sendable {
        /// The keychain account below the service of `CockpitSecretKeychain.dataProtection`.
        public let account: String
        /// Where the value lay in the preferences; only the migration reads and removes it.
        public let legacyKey: String

        public static let userChannelSecret = Item(
            account: "user-channel-secret", legacyKey: "cockpit.user-channel-secret",
        )
        public static let companionPhoneToken = Item(
            account: "companion-phone-token", legacyKey: "cockpit.companion.phone-token",
        )
        public static let externalControlTokenHash = Item(
            account: "external-control-token-hash", legacyKey: "cockpit.external-agents.token-hash",
        )
        /// The bearer token of the outbound connection to the Leitstand relay (ADR 0064). It never lay in
        /// the preferences; the legacy key only satisfies the migration's reader.
        public static let leitstandRelayToken = Item(
            account: "leitstand-relay-token", legacyKey: "cockpit.leitstand.relay-token",
        )
        public static let all = [
            userChannelSecret, companionPhoneToken, externalControlTokenHash, leitstandRelayToken,
        ]
    }

    public enum Lookup: Equatable, Sendable {
        case value(Data)
        /// The keychain answered: no such item.
        case absent
        /// Refused, not answered in time or not loaded yet: nothing is known, so nothing may be replaced.
        case unavailable
    }

    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "secrets")
    /// After a refused read the next try waits this long, so a keychain without entitlement is not
    /// asked on every snapshot.
    static let retryInterval: TimeInterval = 30

    let keychain: CockpitSecretKeychain
    /// The preferences the values came from; nil when there is nothing to migrate.
    private let legacy: UserDefaults?
    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.secrets", qos: .utility)
    private let lock = NSLock()
    private var cache: [Item: Lookup] = [:]
    private var generation: [Item: Int] = [:]
    private var loadingSince: [Item: Date] = [:]
    private var waiters: [Item: [@Sendable (Lookup) -> Void]] = [:]
    private var retryAt: [Item: Date] = [:]
    private let timeout: Duration

    public init(keychain: CockpitSecretKeychain, legacy: UserDefaults?, timeout: Duration = .seconds(2)) {
        self.keychain = keychain
        self.legacy = legacy
        self.timeout = timeout
    }

    /// Starts loading every item, so the synchronous readers find them soon after launch.
    public func prefetch() {
        Item.all.forEach { whenLoaded($0) { _ in } }
    }

    /// The item, waiting at most the deadline; never longer, also when the keychain hangs.
    public func value(_ item: Item) async -> Lookup {
        if let known = known(item) {
            return known
        }
        let once = Once()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            whenLoaded(item) { once.resume($0) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.seconds(timeout)) {
                once.resume(.unavailable)
            }
        }
    }

    /// What is known right now, without waiting; starts a load when nothing is.
    public func current(_ item: Item) -> Lookup {
        if let known = known(item) {
            return known
        }
        whenLoaded(item) { _ in }
        return .unavailable
    }

    /// Replaces the item (nil removes it). The cache holds it at once; the keychain write follows
    /// on the queue. A value that reached the keychain also supersedes an unmigrated legacy one.
    public func set(_ item: Item, _ data: Data?) {
        lock.withLock {
            generation[item, default: 0] += 1
            cache[item] = data.map(Lookup.value) ?? .absent
            retryAt[item] = nil
        }
        queue.async { [self] in
            let stored = data.map { keychain.write(item.account, $0) } ?? keychain.delete(item.account)
            guard stored == errSecSuccess || (data == nil && stored == errSecItemNotFound) else {
                Self.logger.error("\(item.account, privacy: .public) not stored: \(stored)")
                return
            }
            legacy?.removeObject(forKey: item.legacyKey)
        }
    }

    /// Waits for every queued keychain call; for tests.
    func drained() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    // MARK: Loading

    /// The cached answer, or `.unavailable` while a load is overdue or a refused one waits for its retry.
    private func known(_ item: Item) -> Lookup? {
        lock.withLock {
            if let cached = cache[item] {
                return cached
            }
            let now = Date()
            if let retry = retryAt[item], retry > now {
                return .unavailable
            }
            if let since = loadingSince[item], now.timeIntervalSince(since) >= Self.seconds(timeout) {
                return .unavailable
            }
            return nil
        }
    }

    private enum Begin {
        case known(Lookup)
        case waiting
        case load(generation: Int)
    }

    private func whenLoaded(_ item: Item, _ done: @escaping @Sendable (Lookup) -> Void) {
        let begin: Begin = lock.withLock {
            if let cached = cache[item] {
                return .known(cached)
            }
            waiters[item, default: []].append(done)
            guard loadingSince[item] == nil else { return .waiting }
            loadingSince[item] = Date()
            return .load(generation: generation[item, default: 0])
        }
        switch begin {
        case let .known(cached):
            done(cached)
        case .waiting:
            break
        case let .load(started):
            queue.async { [self] in finish(item, load(item), generation: started) }
        }
    }

    private func finish(_ item: Item, _ loaded: Lookup, generation started: Int) {
        let (result, pending): (Lookup, [@Sendable (Lookup) -> Void]) = lock.withLock {
            loadingSince[item] = nil
            let pending = waiters.removeValue(forKey: item) ?? []
            if generation[item, default: 0] != started, let newer = cache[item] {
                return (newer, pending)
            }
            if loaded == .unavailable {
                retryAt[item] = Date().addingTimeInterval(Self.retryInterval)
            } else {
                cache[item] = loaded
            }
            return (loaded, pending)
        }
        pending.forEach { $0(result) }
    }

    /// The one migration: a value still in the preferences is newer than the keychain's (this
    /// build never writes it there), so it replaces the item. It leaves the preferences only once
    /// the keychain holds it, read back; otherwise it stays there and serves this run.
    private func load(_ item: Item) -> Lookup {
        guard let old = legacyValue(item) else { return keychain.lookup(item.account) }
        let written = keychain.write(item.account, old)
        if written == errSecSuccess, keychain.lookup(item.account) == .value(old) {
            legacy?.removeObject(forKey: item.legacyKey)
            Self.logger.notice("\(item.account, privacy: .public) moved to the keychain")
        } else {
            Self.logger.error("\(item.account, privacy: .public) stays in the preferences: \(written)")
        }
        return .value(old)
    }

    private func legacyValue(_ item: Item) -> Data? {
        switch legacy?.object(forKey: item.legacyKey) {
        case let text as String where !text.isEmpty: Data(text.utf8)
        case let data as Data where !data.isEmpty: data
        default: nil
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// The first of the answer and the deadline wins; the other is dropped.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        var continuation: CheckedContinuation<Lookup, Never>?

        func resume(_ value: Lookup) {
            let pending = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: value)
        }
    }
}
