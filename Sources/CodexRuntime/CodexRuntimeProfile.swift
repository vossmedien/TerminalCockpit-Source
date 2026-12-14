import Darwin
import Foundation

public enum CodexHomeOwnership: Sendable {
    case managed
    case existingLocal
}

/// Filesystem and environment isolation for one Codex runtime profile.
public struct CodexRuntimeProfile: Sendable {
    public let homeDirectory: URL
    public let sqliteDirectory: URL
    public let logDirectory: URL
    public let historyDirectory: URL
    public let overridesSQLiteDirectory: Bool
    public let homeOwnership: CodexHomeOwnership
    /// Further `-c` overrides for the app-server, e.g. the Cockpit's own MCP tools.
    public var extraArguments: [String] = []

    public init(
        homeDirectory: URL,
        sqliteDirectory: URL,
        logDirectory: URL,
        overridesSQLiteDirectory: Bool = true,
        homeOwnership: CodexHomeOwnership = .managed,
        historyDirectory: URL? = nil,
    ) {
        self.homeDirectory = homeDirectory
        self.sqliteDirectory = sqliteDirectory
        self.logDirectory = logDirectory
        self.overridesSQLiteDirectory = overridesSQLiteDirectory
        self.homeOwnership = homeOwnership
        self.historyDirectory = historyDirectory ?? homeDirectory
    }

    /// Creates the isolated M0.2 profile. Authentication must use the official Codex login flow.
    public static func spikeDefault(fileManager: FileManager = .default) -> Self {
        let supportRoot = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let cacheRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let identifier = "de.exampleorg.TerminalCockpit.Spike/M0.2"

        return Self(
            homeDirectory: supportRoot.appending(path: identifier, directoryHint: .isDirectory),
            sqliteDirectory: cacheRoot
                .appending(path: identifier, directoryHint: .isDirectory)
                .appending(path: "SQLite", directoryHint: .isDirectory),
            logDirectory: cacheRoot
                .appending(path: identifier, directoryHint: .isDirectory)
                .appending(path: "Logs", directoryHint: .isDirectory),
        )
    }

    /// Creates private directories and rejects linked credentials without reading their contents.
    public func prepare(fileManager: FileManager = .default) throws {
        if homeOwnership == .existingLocal {
            try validateForReadOnlyUse(fileManager: fileManager)
            return
        }
        for directory in [homeDirectory, sqliteDirectory, logDirectory] {
            try validateCanonical(directory, error: .unsafeDirectoryLink(directory))
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700],
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try validatePrivateDirectory(directory, fileManager: fileManager)
        }

        try prepareCredentials(fileManager: fileManager)
    }

    /// Validates an existing isolated profile without creating files or changing metadata.
    /// Missing credentials are allowed so read-only diagnostics can report the signed-out state.
    public func validateForReadOnlyUse(fileManager: FileManager = .default) throws {
        for directory in [homeDirectory, sqliteDirectory, logDirectory] {
            try validateCanonical(directory, error: .unsafeDirectoryLink(directory))
            try validatePrivateDirectory(directory, fileManager: fileManager)
        }

        try validateCanonical(credentialsURL, error: .unexpectedCredentialsLink(credentialsURL))
        guard fileManager.fileExists(atPath: credentialsURL.path) else { return }
        let attributes = try fileManager.attributesOfItem(atPath: credentialsURL.path)
        try CodexCredentialsFilePolicy.validate(
            attributes: attributes,
            expectedOwnerID: getuid(),
            url: credentialsURL,
        )
        let metadata = try CodexCredentialsFileMetadata(attributes: attributes, url: credentialsURL)
        guard metadata.permissions == 0o600 else {
            throw CodexRuntimeProfileError.unsafeCredentialsFile(credentialsURL)
        }
    }

    public var environment: [String: String] {
        var environment = ["CODEX_HOME": homeDirectory.path]
        if overridesSQLiteDirectory {
            environment["CODEX_SQLITE_HOME"] = sqliteDirectory.path
        }
        return environment
    }

    /// Retains only non-secret host context needed by system and network diagnostics, then applies
    /// the profile-specific Codex directories. Global API keys, auth tokens and credential helpers
    /// are intentionally not inherited. `cliAliasDirectory` (see `CodexCLIAlias`) is appended to PATH
    /// when children must start the launched CLI by name.
    public func isolatedEnvironment(
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        cliAliasDirectory: URL? = nil,
    ) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in hostEnvironment {
            guard Self.allowedHostEnvironmentKeys.contains(key),
                  Self.isSafeHostEnvironmentValue(value, for: key)
            else { continue }
            result[key] = value
        }
        result["HOME"] = homeOwnership == .existingLocal
            ? FileManager.default.homeDirectoryForCurrentUser.path : homeDirectory.path
        result["PATH"] = Self.trustedExecutablePath(appending: cliAliasDirectory)
        environment.forEach { result[$0.key] = $0.value }
        return result
    }

    public var arguments: [String] {
        arguments(overridingLogDirectory: logDirectory)
    }

    /// Returns the profile arguments while routing runtime logs to a caller-owned private directory.
    /// Codex's start-up update question waits for a key; the Cockpit runs `codex update` itself.
    public func arguments(overridingLogDirectory logDirectory: URL) -> [String] {
        ["-c", "log_dir=\(Self.configString(logDirectory.path))", "-c", "check_for_update_on_startup=false"]
            + extraArguments
    }

    /// Revalidates the post-login credentials file without reading its contents or changing metadata.
    public func requirePrivateCredentials(
        fileManager: FileManager = .default,
    ) throws -> CodexCredentialsFileMetadata {
        try validateCanonical(homeDirectory, error: .unsafeDirectoryLink(homeDirectory))
        try validatePrivateDirectory(homeDirectory, fileManager: fileManager)
        try validateCanonical(credentialsURL, error: .unexpectedCredentialsLink(credentialsURL))
        guard fileManager.fileExists(atPath: credentialsURL.path) else {
            throw CodexRuntimeProfileError.missingCredentials(credentialsURL)
        }

        let attributes = try fileManager.attributesOfItem(atPath: credentialsURL.path)
        try CodexCredentialsFilePolicy.validate(
            attributes: attributes,
            expectedOwnerID: getuid(),
            url: credentialsURL,
        )
        let metadata = try CodexCredentialsFileMetadata(attributes: attributes, url: credentialsURL)
        guard metadata.permissions == 0o600 else {
            throw CodexRuntimeProfileError.unsafeCredentialsFile(credentialsURL)
        }
        return metadata
    }
}

extension CodexRuntimeProfile {
    private var credentialsURL: URL {
        homeDirectory.appending(path: "auth.json", directoryHint: .notDirectory)
    }

    private func prepareCredentials(fileManager: FileManager) throws {
        try validateCanonical(credentialsURL, error: .unexpectedCredentialsLink(credentialsURL))

        if fileManager.fileExists(atPath: credentialsURL.path) {
            let attributes = try fileManager.attributesOfItem(atPath: credentialsURL.path)
            try CodexCredentialsFilePolicy.validate(
                attributes: attributes,
                expectedOwnerID: getuid(),
                url: credentialsURL,
            )
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credentialsURL.path)
        }
    }

    func validateCanonical(_ url: URL, error: CodexRuntimeProfileError) throws {
        let path = url.path
        guard url.isFileURL,
              canonicalPath(for: url) == path,
              hasNoSymbolicLinkComponent(url)
        else {
            throw error
        }
    }

    private func validatePrivateDirectory(_ url: URL, fileManager: FileManager) throws {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700
        else {
            throw CodexRuntimeProfileError.unsafeDirectory(url)
        }
    }

    private func hasNoSymbolicLinkComponent(_ url: URL) -> Bool {
        var currentPath = ""
        for component in url.pathComponents {
            currentPath = component == "/"
                ? "/"
                : (currentPath as NSString).appendingPathComponent(component)
            var status = stat()
            let result = currentPath.withCString { lstat($0, &status) }
            if result == 0, status.st_mode & S_IFMT == S_IFLNK {
                return false
            }
            if result != 0, errno != ENOENT {
                return false
            }
        }
        return true
    }

    func canonicalPath(for url: URL) -> String? {
        var cursor = url
        var missingComponents: [String] = []
        while true {
            if let resolved = resolvedPath(cursor.path) {
                return missingComponents.reversed().reduce(resolved) {
                    ($0 as NSString).appendingPathComponent($1)
                }
            }
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path, !cursor.lastPathComponent.isEmpty else { return nil }
            missingComponents.append(cursor.lastPathComponent)
            cursor = parent
        }
    }

    func resolvedPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = buffer.withUnsafeMutableBufferPointer { output in
            path.withCString { realpath($0, output.baseAddress) }
        }
        guard result != nil else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }
}

enum CodexCredentialsFilePolicy {
    static func validate(
        attributes: [FileAttributeKey: Any],
        expectedOwnerID: uid_t,
        url: URL,
    ) throws {
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: expectedOwnerID),
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1
        else {
            throw CodexRuntimeProfileError.unsafeCredentialsFile(url)
        }
    }
}
