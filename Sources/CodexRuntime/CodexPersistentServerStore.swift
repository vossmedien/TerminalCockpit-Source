import CryptoKit
import Darwin
import Foundation
import Security

struct CodexPersistentServerRecord: Codable, Sendable {
    let version: Int
    let identity: CodexManagedProcessIdentity
    let url: URL
    let runtimeIdentifier: String
    var coordinationConfiguration: CodexCoordinationConfigurationProof?
}

/// Files survive an app restart only for the native process lifetime. PID/start time,
/// profile binding and host lookup must all agree before an endpoint is adopted.
struct CodexPersistentServerStore: Sendable {
    let key: String
    let directory: URL
    let tokenURL: URL
    let configurationURL: URL
    let recordURL: URL

    init(scope: String, root: URL? = nil, createDirectory: Bool = true) throws {
        key = Self.runtimeIdentifier(scope: scope)
        let selectedRoot = try root ?? Self.defaultRoot(for: key, createDirectory: createDirectory)
        directory = selectedRoot.appendingPathComponent("terminal-cockpit-\(getuid())-\(key)")
        tokenURL = directory.appendingPathComponent("capability")
        configurationURL = directory.appendingPathComponent("configuration")
        recordURL = directory.appendingPathComponent("connection.json")
        if createDirectory {
            let result = mkdir(directory.path, 0o700)
            guard result == 0 || errno == EEXIST else { throw CodexManagedServerError.privateDirectory }
        }
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            guard !createDirectory, errno == ENOENT else { throw CodexManagedServerError.privateDirectory }
            return
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            throw CodexManagedServerError.privateDirectory
        }
    }

    /// Observation never creates a directory/lock or repairs stale private metadata.
    func existingProcess(hostPID: Int32?) throws -> CodexSessionServerPolicy.RetainedProcessState {
        if let record = try record() {
            guard record.identity.pid > 0 else { return .unknown }
            if hostPID == nil || hostPID == record.identity.pid,
               CodexManagedProcessIdentity.capture(record.identity.pid) == record.identity {
                return .present(.init(
                    processIdentifier: record.identity.pid,
                    seconds: record.identity.seconds, microseconds: record.identity.microseconds,
                ))
            }
            // A receipt that outlived its process (crash, reboot, killed host) is no retained
            // backend. Without a host session and without an active controller its absence is
            // proven; anything else stays unknown. A stale receipt kept every account switch of a
            // parked session refused for good (19.10.2026, five Zweit sessions at 0 %).
            guard hostPID == nil, CodexManagedProcessIdentity.isGone(record.identity) else { return .unknown }
            let descriptor = try lockExistingController()
            if let descriptor {
                flock(descriptor, LOCK_UN); close(descriptor)
            }
            return .absent
        }
        guard hostPID == nil else { return .unknown }
        let descriptor = try lockExistingController()
        defer {
            if let descriptor {
                flock(descriptor, LOCK_UN); close(descriptor)
            }
        }
        // Startup writes metadata before its receipt. Neither an active controller nor partial
        // metadata can prove absence; stale receipts remain unknown until normal lifecycle cleanup.
        guard try record() == nil, !Self.exists(tokenURL), !Self.exists(configurationURL) else { return .unknown }
        return .absent
    }

    func lockExistingController() throws -> Int32? {
        let url = directory.appendingPathComponent("controller.lock")
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT {
            return nil
        }
        guard descriptor >= 0 else { throw CodexManagedServerError.privateDirectory }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1,
              flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw CodexManagedServerError.unavailable
        }
        return descriptor
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    func prepareToken(configuration: String, processExists: Bool) throws -> String {
        let expected = Data(configuration.utf8)
        let binding = try CodexPrivateRuntimeFile.read(configurationURL)
        if processExists {
            guard binding == expected,
                  let data = try CodexPrivateRuntimeFile.read(tokenURL, maximumBytes: 128),
                  let token = String(data: data, encoding: .utf8),
                  Data(base64Encoded: token)?.count == 32 else {
                throw CodexManagedServerError.unavailable
            }
            return token
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CodexManagedServerError.privateDirectory
        }
        let token = Data(bytes).base64EncodedString()
        try CodexPrivateRuntimeFile.replace(expected, at: configurationURL)
        try CodexPrivateRuntimeFile.replace(Data(token.utf8), at: tokenURL)
        unlink(recordURL.path)
        return token
    }

    func retainedLaunchProfile(
        executable: URL, requested: CodexRuntimeProfile,
    ) throws -> (profile: CodexRuntimeProfile, token: String) {
        do {
            let configuration = try Self.configuration(executable: executable, profile: requested)
            let token = try prepareToken(configuration: configuration, processExists: true)
            return (requested, token)
        } catch CodexManagedServerError.unavailable {
            if let unbound = requested.withoutCockpitDelegationSessionBinding {
                let configuration = try Self.configuration(executable: executable, profile: unbound)
                do {
                    let token = try prepareToken(configuration: configuration, processExists: true)
                    return (unbound, token)
                } catch CodexManagedServerError.unavailable {
                    // The saved profile may be an even older backend without Cockpit tools.
                }
            }
            guard let legacy = requested.withoutCockpitDelegationArguments else {
                throw CodexManagedServerError.unavailable
            }
            let configuration = try Self.configuration(executable: executable, profile: legacy)
            let token = try prepareToken(configuration: configuration, processExists: true)
            return (legacy, token)
        }
    }

    func launchToken(executable: URL, profile: CodexRuntimeProfile, processExists: Bool) throws -> String {
        if processExists {
            return try retainedLaunchProfile(executable: executable, requested: profile).token
        }
        let configuration = try Self.configuration(executable: executable, profile: profile)
        return try prepareToken(configuration: configuration, processExists: false)
    }

    /// A live host scope cannot regain its capability by starting another server or replacing
    /// its files. Explicit orphan stop has separate identity guards; this read grants no stop.
    /// The saved capability is intact, so a refused retained launch can only be a profile mismatch.
    var hasValidToken: Bool {
        guard let data = try? CodexPrivateRuntimeFile.read(tokenURL, maximumBytes: 128),
              let token = String(data: data, encoding: .utf8) else { return false }
        return Data(base64Encoded: token)?.count == 32
    }

    func requireRetainedConnectionMetadata(requireRecord: Bool = true) throws {
        guard try CodexPrivateRuntimeFile.read(configurationURL) != nil,
              try CodexPrivateRuntimeFile.read(tokenURL, maximumBytes: 128) != nil,
              try !requireRecord || CodexPrivateRuntimeFile.read(recordURL) != nil else {
            throw CodexManagedServerError.retainedConnectionLost
        }
    }

    func record() throws -> CodexPersistentServerRecord? {
        guard let data = try CodexPrivateRuntimeFile.read(recordURL) else { return nil }
        let record = try JSONDecoder().decode(CodexPersistentServerRecord.self, from: data)
        guard record.version == 1, Self.valid(record.url),
              record.runtimeIdentifier == Self.instanceIdentifier(key: key, identity: record.identity) else {
            throw CodexManagedServerError.invalidAnnouncement
        }
        return record
    }

    func save(identity: CodexManagedProcessIdentity, endpoint: CodexManagedServerEndpoint) throws {
        let record = CodexPersistentServerRecord(
            version: 1, identity: identity, url: endpoint.url, runtimeIdentifier: endpoint.runtimeIdentifier,
            coordinationConfiguration: nil,
        )
        try CodexPrivateRuntimeFile.replace(JSONEncoder().encode(record), at: recordURL)
    }

    func hasLiveRecordedProcess() throws -> Bool {
        guard let record = try record() else { return false }
        return CodexManagedProcessIdentity.capture(record.identity.pid) == record.identity
    }

    /// Partial/invalid receipts must never be reinterpreted as an orphan eligible for stop.
    var hasConnectionMetadata: Bool {
        Self.exists(recordURL) || Self.exists(tokenURL) || Self.exists(configurationURL)
    }

    func removeConnection() {
        // Keep directory/lock inode stable even when another controller is acquiring it.
        unlink(recordURL.path)
        unlink(tokenURL.path)
        unlink(configurationURL.path)
    }

    static func valid(_ url: URL) -> Bool {
        url.scheme == "ws" && url.host == "127.0.0.1"
            && (url.port.map { (1 ... 65535).contains($0) } ?? false)
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
    }

    static func configuration(executable: URL, profile: CodexRuntimeProfile) throws -> String {
        let values = [
            executable.resolvingSymlinksInPath().path,
            profile.homeDirectory.path,
            profile.sqliteDirectory.path,
            profile.logDirectory.path,
            String(profile.overridesSQLiteDirectory),
            profile.homeOwnership == .existingLocal ? "existingLocal" : "managed",
        ] + profile.arguments
        return try digest(JSONEncoder().encode(values))
    }

    static func runtimeIdentifier(scope: String) -> String {
        "codex-server-" + digest(Data(scope.utf8))
    }

    static func instanceIdentifier(key: String, identity: CodexManagedProcessIdentity) -> String {
        let fields = [
            key,
            String(identity.pid),
            String(identity.seconds),
            String(identity.microseconds),
            identity.executable,
        ]
        return "codex-instance-" + digest(Data(fields.joined(separator: "\0").utf8))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private extension CodexPersistentServerStore {
    private static func defaultRoot(for key: String, createDirectory: Bool) throws -> URL {
        if let legacy = try legacyRootIfNeeded(for: key) {
            return legacy
        }
        let application = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Terminal Cockpit", isDirectory: true)
        let durable = application.appendingPathComponent("Codex Runtime", isDirectory: true)
        if createDirectory {
            let applicationResult = mkdir(application.path, 0o700)
            guard applicationResult == 0 || errno == EEXIST else {
                throw CodexManagedServerError.privateDirectory
            }
            var parentInfo = stat()
            guard lstat(application.path, &parentInfo) == 0,
                  parentInfo.st_mode & S_IFMT == S_IFDIR,
                  parentInfo.st_uid == getuid(), parentInfo.st_mode & 0o777 == 0o700 else {
                throw CodexManagedServerError.privateDirectory
            }
            let result = mkdir(durable.path, 0o700)
            guard result == 0 || errno == EEXIST else { throw CodexManagedServerError.privateDirectory }
        }
        var info = stat()
        if lstat(durable.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
                throw CodexManagedServerError.privateDirectory
            }
        } else if errno != ENOENT || createDirectory {
            throw CodexManagedServerError.privateDirectory
        }
        return durable
    }
}
