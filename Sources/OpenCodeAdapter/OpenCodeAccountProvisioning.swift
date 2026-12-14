import CryptoKit
import Darwin
import Foundation

/// Keeps the Goal plugin enabled in both OpenCode's server and terminal CLI configuration.
/// OpenCode installs npm plugins into the isolated account cache when it starts.
public enum OpenCodeAccountProvisioning {
    public static let goalPlugin = "@prevalentware/opencode-goal-plugin@0.1.72"

    /// `linksGlobalRules` false keeps the account's global `AGENTS.md` out of a tile's config: a role
    /// tile whose role file replaces it (`OpenCodeRoleInstructions`). The account config keeps it.
    public static func provision(
        home: URL, configHome: URL? = nil, inlineConfiguration: String? = nil, linksGlobalRules: Bool = true,
        fileManager: FileManager = .default,
    ) throws {
        // A tile's config lives apart from the account config so its managed service and its inline
        // model, permissions and MCP environment are its own (review 7, blocker 1). Everything the
        // account config holds besides the service port (its MCP servers, AGENTS.md and skills) is
        // linked into the tile config, so a tile sees exactly what the account sees. Data and cache
        // stay in the shared account home: one session store, one login, no copy (review 8, blocker 1).
        let accountDirectory = home.appending(path: ".config/opencode", directoryHint: .isDirectory)
        let configDirectory = (configHome ?? home.appending(path: ".config", directoryHint: .isDirectory))
            .appending(path: "opencode", directoryHint: .isDirectory)
        let isTile = configDirectory.standardizedFileURL != accountDirectory.standardizedFileURL
        do {
            try fileManager.createDirectory(
                at: configDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
            )
            if isTile {
                try ensureAccountConfig(accountDirectory, fileManager: fileManager)
                try linkEntries(
                    of: accountDirectory, into: configDirectory, globalRules: linksGlobalRules,
                    fileManager: fileManager,
                )
            } else {
                try ensureAccountConfig(accountDirectory, fileManager: fileManager)
            }
            try ensureServicePort(
                in: configDirectory.appending(path: "service.json"), inlineConfiguration: inlineConfiguration,
                fileManager: fileManager,
            )
        } catch let error as OpenCodeAccountProvisioningError {
            throw error
        } catch {
            throw OpenCodeAccountProvisioningError.configurationUnavailable(
                path: configDirectory.path, reason: error.localizedDescription,
            )
        }
    }

    /// The account config itself: the goal plugin in both the server and the CLI config. It is the
    /// single source for MCP servers, AGENTS.md and skills; a tile links to it.
    private static func ensureAccountConfig(_ directory: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        try ensurePlugin(in: directory.appending(path: "opencode.json"), fileManager: fileManager)
        try ensurePlugin(in: directory.appending(path: "cli.json"), fileManager: fileManager)
    }

    /// Links every account config entry into the tile config; only the service port stays the tile's
    /// own. A regular `opencode.json`/`cli.json` left by the older tile layout (plugin only) is
    /// replaced by the link, so a tile really sees the account's MCP servers, AGENTS.md and skills.
    private static func linkEntries(
        of source: URL, into target: URL, globalRules: Bool, fileManager: FileManager,
    ) throws {
        let entries = (try? fileManager.contentsOfDirectory(atPath: source.path)) ?? []
        for name in entries where name != "service.json" {
            let from = source.appending(path: name)
            let to = target.appending(path: name)
            let existing = try? fileManager.destinationOfSymbolicLink(atPath: to.path)
            // Only the link this provisioning made goes; a file of another origin stays untouched.
            if name == globalRulesFile, !globalRules {
                if let existing, URL(fileURLWithPath: existing).resolvingSymlinksInPath().path
                    == from.resolvingSymlinksInPath().path {
                    try fileManager.removeItem(at: to)
                }
                continue
            }
            if let existing, URL(fileURLWithPath: existing).resolvingSymlinksInPath().path
                == from.resolvingSymlinksInPath().path {
                continue
            }
            if fileManager.fileExists(atPath: to.path), existing == nil,
               ["opencode.json", "cli.json"].contains(name) {
                try fileManager.removeItem(at: to)
            }
            guard !fileManager.fileExists(atPath: to.path), existing == nil else { continue }
            try fileManager.createSymbolicLink(at: to, withDestinationURL: from)
        }
    }

    /// The isolated home's own managed service port. The tile and the goal command must reach the
    /// same OpenCode server, while the user's own service owns the default port: `api` without
    /// `--standalone` otherwise fails to start a second service on that port (review 6, blocker 1).
    /// The port is recorded once per home and then kept, so a running service stays reachable.
    /// The digest of the inline config the running service was started with. A service keeps the
    /// config of its start; a launch with a different model or permissions must replace it
    /// (review 8, point 5).
    public static func configuredDigest(in configHome: URL) -> String? {
        let file = configHome.appending(path: "opencode/service.json")
        guard let data = try? Data(contentsOf: file),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return object["config"] as? String
    }

    public static func digest(of inlineConfiguration: String) -> String {
        SHA256.hash(data: Data(inlineConfiguration.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func ensureServicePort(
        in file: URL, inlineConfiguration: String? = nil, fileManager: FileManager,
    ) throws {
        var object: [String: Any] = [:]
        if fileManager.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            if let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                object = parsed
            }
        }
        if let inlineConfiguration {
            object["config"] = digest(of: inlineConfiguration)
        }
        if let port = object["port"] as? Int, (1024 ... 65535).contains(port) {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try data.write(to: file, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return
        }
        object["port"] = freeLoopbackPort()
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: file, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Binds a loopback port once to prove it is free, then closes it again. A collision is unlikely
    /// without a recorded port; binding keeps a broken start visible instead of failing later.
    private static func freeLoopbackPort() -> Int {
        for _ in 0 ..< 20 {
            let candidate = Int.random(in: 49600 ... 64800)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(candidate).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            guard descriptor >= 0 else { continue }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(descriptor)
            if bound == 0 {
                return candidate
            }
        }
        return Int.random(in: 49600 ... 64800)
    }

    private static func ensurePlugin(in file: URL, fileManager: FileManager) throws {
        var object: [String: Any] = [:]
        if fileManager.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            let parsed: Any
            do {
                parsed = try JSONSerialization.jsonObject(with: data)
            } catch {
                throw OpenCodeAccountProvisioningError.invalidConfiguration(path: file.path)
            }
            guard let parsedObject = parsed as? [String: Any] else {
                throw OpenCodeAccountProvisioningError.invalidConfiguration(path: file.path)
            }
            object = parsedObject
        }
        let plugins: [Any]
        if let configured = object["plugins"] {
            guard let values = configured as? [Any] else {
                throw OpenCodeAccountProvisioningError.invalidConfiguration(path: file.path)
            }
            plugins = values
        } else {
            plugins = []
        }
        // Earlier builds wrote the unpinned name; replace every other goal-plugin version with the pin
        // so OpenCode never loads two copies of the plugin.
        let goalEntries = plugins.filter(isGoalPlugin)
        guard goalEntries.count != 1 || !isPinnedGoalPlugin(goalEntries[0]) else { return }
        object["plugins"] = plugins.filter { !isGoalPlugin($0) } + [goalPlugin]
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes],
        )
        try data.write(to: file, options: .atomic)
    }

    private static let goalPackage = "@prevalentware/opencode-goal-plugin"
    /// OpenCode's global rules in a config directory (opencode.ai/v2/docs/instructions).
    private static let globalRulesFile = "AGENTS.md"

    /// Any version of the goal plugin, pinned or not.
    private static func isGoalPlugin(_ entry: Any) -> Bool {
        guard let name = pluginName(entry) else { return false }
        return name == goalPackage || name.hasPrefix(goalPackage + "@")
    }

    private static func isPinnedGoalPlugin(_ entry: Any) -> Bool {
        pluginName(entry) == goalPlugin
    }

    private static func pluginName(_ entry: Any) -> String? {
        entry as? String ?? (entry as? [String: Any])?["package"] as? String
    }
}

public enum OpenCodeAccountProvisioningError: LocalizedError, Equatable {
    case configurationUnavailable(path: String, reason: String)
    case invalidConfiguration(path: String)

    public var errorDescription: String? {
        switch self {
        case let .configurationUnavailable(path, reason):
            "OpenCode kann nicht starten: Das Goal-Plugin \(OpenCodeAccountProvisioning.goalPlugin) "
                + "konnte im isolierten Account nicht eingerichtet werden (\(path)): \(reason). "
                + "Bitte Schreibrechte und Speicherplatz prüfen."
        case let .invalidConfiguration(path):
            "OpenCode kann nicht starten: Die vorhandene Konfiguration \(path) ist kein gültiges JSON; "
                + "das Goal-Plugin wurde nicht eingerichtet. Bitte die Datei korrigieren und erneut starten."
        }
    }
}
