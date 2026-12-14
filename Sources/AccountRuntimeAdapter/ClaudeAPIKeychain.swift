import AccountFeature
import CoreDomain
import Foundation

/// Account-bound data-protection keychain entries; presence never claims successful API access.
/// The usage monitor asks every 30 s; five-minute caches keep the keychain at well under one read
/// per minute and are invalidated immediately on save or removal.
public final class KeychainPresenceCache: @unchecked Sendable {
    public static let shared = KeychainPresenceCache()
    private let lock = NSLock()
    private var values: [String: (stored: Bool, expires: Date)] = [:]
    private let lifetime: TimeInterval = 300

    func value(id: String) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = values[id] else { return nil }
        guard entry.expires > Date() else {
            values[id] = nil
            return nil
        }
        return entry.stored
    }

    func store(id: String, stored: Bool) {
        lock.lock()
        defer { lock.unlock() }
        values[id] = (stored, Date().addingTimeInterval(lifetime))
    }

    func invalidate(id: String) {
        lock.lock()
        defer { lock.unlock() }
        values[id] = nil
    }
}

private func invalidateCaches(id: String) {
    KeychainPresenceCache.shared.invalidate(id: id)
    Task { await ClaudeAPIKeyReader.shared.invalidate(id: id) }
}

public struct ClaudeAPIKeychain: ClaudeAPICredentials {
    public static let service = "de.exampleorg.TerminalCockpit.claude-api"

    public init() {}

    public func state(accountID: AccountID) throws -> ClaudeAPIKeyState {
        let keychain = entry(accountID)
        let id = keychain.service + "|" + keychain.account
        if let stored = KeychainPresenceCache.shared.value(id: id) {
            return stored ? .stored : .missing
        }
        let stored = try keychain.isConfigured()
        KeychainPresenceCache.shared.store(id: id, stored: stored)
        return stored ? .stored : .missing
    }

    public func save(_ key: String, accountID: AccountID) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 4096,
              !key.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              }) else { throw ClaudeAPICredentialError.invalidKey }
        let keychain = entry(accountID)
        try keychain.save(key)
        invalidateCaches(id: keychain.service + "|" + keychain.account)
    }

    public func remove(accountID: AccountID) throws {
        let keychain = entry(accountID)
        try keychain.removeExplicitly()
        invalidateCaches(id: keychain.service + "|" + keychain.account)
    }

    public func read(accountID: AccountID) async -> String? {
        let keychain = entry(accountID)
        return await ClaudeAPIKeyReader.shared.read(id: keychain.service + "|" + keychain.account) {
            await ProviderBudgetKeyReader.read(keychain)
        }
    }

    /// "Status prüfen": the HTTP status of one authenticated `GET https://api.anthropic.com/v1/models`
    /// (platform.claude.com/docs/en/api/overview: `Authorization: Bearer <key>`, `anthropic-version`
    /// required, `anthropic-workspace-id` for keys not scoped to a workspace; 200, or 401 for a rejected
    /// key). `nil` without a stored key. The key goes to Anthropic's host only, never via a redirect.
    public func onlineStatus(accountID: AccountID, workspaceID: String?) async throws -> Int? {
        guard let key = await read(accountID: accountID) else {
            // A stored key that could not be read in time is not "no key".
            guard try state(accountID: accountID) == .missing
            else { throw ClaudeAPICredentialError.keychainUnavailable }
            return nil
        }
        guard let url = URL(string: "https://api.anthropic.com/v1/models?limit=1") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if let workspaceID, !workspaceID.isEmpty {
            request.setValue(workspaceID, forHTTPHeaderField: "anthropic-workspace-id")
        }
        let (_, response) = try await ProviderBudgetTransport.live()(request)
        return (response as? HTTPURLResponse)?.statusCode
    }

    func entry(_ id: AccountID) -> ProviderBudgetKeychain {
        ProviderBudgetKeychain(
            service: Self.service, account: id.rawValue.uuidString,
            dataProtection: true,
        )
    }
}

/// Authentication consumers share a pending read; contention must not masquerade as a missing key.
actor ClaudeAPIKeyReader {
    static let shared = ClaudeAPIKeyReader()
    private var inFlight: [String: Task<String?, Never>] = [:]
    private var cached: [String: (value: String?, expires: Date)] = [:]
    private let lifetime: TimeInterval = 300

    func read(id: String, query: @escaping @Sendable () async -> String?) async -> String? {
        if let entry = cached[id], entry.expires > Date() {
            return entry.value
        }
        if let pending = inFlight[id] {
            return await pending.value
        }
        let pending = Task { await query() }
        inFlight[id] = pending
        defer { inFlight[id] = nil }
        let value = await pending.value
        cached[id] = (value, Date().addingTimeInterval(lifetime))
        return value
    }

    func invalidate(id: String) {
        cached[id] = nil
    }
}
