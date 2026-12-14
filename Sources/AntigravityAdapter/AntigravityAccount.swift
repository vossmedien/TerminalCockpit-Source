import CoreDomain
import Foundation

/// One Google AI / Antigravity CLI account: either the existing local login (`~/.gemini`) or an
/// isolated home under `Application Support/Terminal Cockpit/Accounts/<id>/AntigravityHome`.
public struct AntigravityAccount: Codable, Equatable, Identifiable, Sendable {
    public let id: AccountID
    public var alias: String
    public let isolated: Bool
    /// Share of the quota kept back from automatic work; `nil` or `0` means no reserve.
    public var workReservePercent: Int?

    public init(
        id: AccountID = AccountID(),
        alias: String,
        isolated: Bool,
        workReservePercent: Int? = nil,
    ) {
        self.id = id
        self.alias = alias
        self.isolated = isolated
        self.workReservePercent = workReservePercent
    }
}

/// Stored Antigravity accounts in user order. Reading is cached against raw bytes so hot paths
/// (`isAntigravityAccount`) do not repeatedly decode JSON.
public enum AntigravityAccountStore {
    public static let storageKey = "cockpit.antigravity.accounts"
    /// Deterministic ID for the connected local `~/.gemini` login, mirroring Claude's local profile.
    public static let localAccountID = AccountID(rawValue: UUID(uuid: (
        0xA9, 0x71, 0xA0, 0x00, 0x00, 0x00, 0x40, 0x00,
        0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    )))
    public static let defaultLocalAlias = "Google AI (lokal)"

    private struct Cache {
        let raw: Data?
        let accounts: [AntigravityAccount]
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: Cache?

    public static func load(_ defaults: UserDefaults) -> [AntigravityAccount] {
        let raw = defaults.data(forKey: storageKey)
        cacheLock.lock()
        if let cache, cache.raw == raw {
            let accounts = cache.accounts
            cacheLock.unlock()
            return accounts
        }
        cacheLock.unlock()
        let accounts = decoded(raw)
        cacheLock.lock()
        cache = Cache(raw: raw, accounts: accounts)
        cacheLock.unlock()
        return accounts
    }

    public static func save(_ accounts: [AntigravityAccount], _ defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        defaults.set(data, forKey: storageKey)
        cacheLock.lock()
        cache = Cache(raw: data, accounts: accounts)
        cacheLock.unlock()
    }

    public static func isAntigravityAccount(_ id: AccountID, defaults: UserDefaults) -> Bool {
        id == localAccountID || load(defaults).contains { $0.id == id }
    }

    public static func alias(of id: AccountID, defaults: UserDefaults) -> String? {
        load(defaults).first { $0.id == id }?.alias
    }

    public static func account(_ id: AccountID, defaults: UserDefaults) -> AntigravityAccount? {
        load(defaults).first { $0.id == id }
    }

    private static func decoded(_ raw: Data?) -> [AntigravityAccount] {
        raw.flatMap { try? JSONDecoder().decode([AntigravityAccount].self, from: $0) } ?? []
    }
}

/// Manages isolated Antigravity homes without touching or copying the user's `~/.gemini` tokens.
public enum AntigravityAccountFolders {
    public static func applicationSupportRoot(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        return base.appending(path: "Terminal Cockpit", directoryHint: .isDirectory)
    }

    public static func homeDirectory(
        for accountID: AccountID,
        supportRoot: URL? = nil,
        fileManager: FileManager = .default,
    ) -> URL {
        let root = supportRoot ?? applicationSupportRoot(fileManager: fileManager)
        return root
            .appending(path: "Accounts", directoryHint: .isDirectory)
            .appending(path: accountID.rawValue.uuidString, directoryHint: .isDirectory)
            .appending(path: "AntigravityHome", directoryHint: .isDirectory)
    }

    /// Prepares an isolated `HOME` for `agy` and links shared global rules (`GEMINI.md`), hooks
    /// (`hooks.json`), skills (`~/.agents/skills`) and an account-scoped `mcp_config.json` (never
    /// per-tile session IDs, which belong only in the tile's launch environment, and never other
    /// MCP servers' credentials).
    public static func prepareIsolatedHome(
        at home: URL,
        realHome: URL? = nil,
        accountEnvironment: [String: String]? = nil,
        fileManager: FileManager = .default,
    ) throws {
        let configDir = home.appending(path: ".gemini/config", directoryHint: .isDirectory)
        let agentsDir = home.appending(path: ".agents", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        let userHome = realHome ?? fileManager.homeDirectoryForCurrentUser
        linkIfSourceExists(
            source: userHome.appending(path: ".gemini/config/GEMINI.md"),
            destination: configDir.appending(path: "GEMINI.md"),
            fileManager: fileManager,
        )
        linkIfSourceExists(
            source: userHome.appending(path: ".gemini/config/hooks.json"),
            destination: configDir.appending(path: "hooks.json"),
            fileManager: fileManager,
        )
        linkIfSourceExists(
            source: userHome.appending(path: ".agents/skills"),
            destination: agentsDir.appending(path: "skills"),
            fileManager: fileManager,
        )
        provisionMCPConfig(
            from: userHome.appending(path: ".gemini/config/mcp_config.json"),
            to: configDir.appending(path: "mcp_config.json"),
            accountEnvironment: accountEnvironment,
            fileManager: fileManager,
        )
    }

    /// Copies only the `terminal-cockpit` server definition with account-level identity (stripping
    /// any session ID or unrelated server credentials) and writes with `0600` permissions.
    private static func provisionMCPConfig(
        from source: URL,
        to destination: URL,
        accountEnvironment: [String: String]?,
        fileManager: FileManager,
    ) {
        guard let accountEnvironment, !accountEnvironment.isEmpty,
              fileManager.fileExists(atPath: source.path),
              let data = try? Data(contentsOf: source),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              var cockpit = servers["terminal-cockpit"] as? [String: Any]
        else { return }
        var env = cockpit["env"] as? [String: String] ?? [:]
        env.removeValue(forKey: "TERMINAL_COCKPIT_SESSION_ID")
        for (key, value) in accountEnvironment where key != "TERMINAL_COCKPIT_SESSION_ID" {
            env[key] = value
        }
        cockpit["env"] = env
        let scoped: [String: Any] = ["mcpServers": ["terminal-cockpit": cockpit]]
        guard let encoded = try? JSONSerialization.data(
            withJSONObject: scoped, options: [.prettyPrinted, .sortedKeys],
        ) else { return }
        if (try? Data(contentsOf: destination)) == encoded {
            return
        }
        try? encoded.write(to: destination, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    private static func linkIfSourceExists(source: URL, destination: URL, fileManager: FileManager) {
        guard fileManager.fileExists(atPath: source.path),
              !fileManager.fileExists(atPath: destination.path)
        else { return }
        try? fileManager.createSymbolicLink(at: destination, withDestinationURL: source)
    }
}
