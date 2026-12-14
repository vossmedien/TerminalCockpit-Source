import Foundation

/// Validated process inputs for one local terminal session.
public struct TerminalLaunchConfiguration: Equatable, Sendable {
    private static let maximumArgumentCount = 4096
    private static let maximumArgumentBytes = 65536
    private static let maximumEnvironmentEntries = 4096
    private static let maximumEnvironmentKeyBytes = 1024
    private static let maximumEnvironmentValueBytes = 262_144
    private static let maximumEnvironmentBytes = 1_048_576

    public let executable: URL
    public let arguments: [String]
    public let workingDirectory: URL
    public let environment: [String: String]
    /// False when `environment` is already complete: keys it leaves out stay unset instead of
    /// coming back from the app's own environment.
    public let inheritsEnvironment: Bool
    public let scrollbackLines: Int
    /// Set when the process should outlive the app in the persistent terminal host (ADR 0028).
    public private(set) var persistence: TerminalPersistence?

    public init(
        executable: URL,
        arguments: [String] = [],
        workingDirectory: URL,
        environment: [String: String] = [:],
        inheritsEnvironment: Bool = true,
        scrollbackLines: Int = 2000,
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.inheritsEnvironment = inheritsEnvironment
        self.scrollbackLines = scrollbackLines
    }

    /// The same launch, kept alive under `key` when the terminal engine supports it.
    public func persisting(_ persistence: TerminalPersistence?) -> Self {
        var copy = self
        copy.persistence = persistence
        return copy
    }

    /// Rejects non-absolute, missing or non-runnable paths and unbounded scrollback values. The
    /// executable of a process on another Mac lies there (ADR 0063); that Mac's host checks it.
    public func validate(fileManager: FileManager = .default) throws {
        guard executable.isFileURL, executable.path.hasPrefix("/") else {
            throw TerminalError.executableIsNotAbsolute
        }
        if persistence?.remote == nil {
            guard fileManager.fileExists(atPath: executable.path) else {
                throw TerminalError.executableIsMissing(executable.path)
            }
            guard fileManager.isExecutableFile(atPath: executable.path) else {
                throw TerminalError.executableIsNotRunnable(executable.path)
            }
        }
        guard workingDirectory.isFileURL, workingDirectory.path.hasPrefix("/") else {
            throw TerminalError.workingDirectoryIsNotAbsolute
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: workingDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw TerminalError.workingDirectoryIsMissing(workingDirectory.path)
        }
        try validateArguments()
        try validateEnvironment()
        guard (0 ... 100_000).contains(scrollbackLines) else {
            throw TerminalError.invalidScrollback(scrollbackLines)
        }
    }
}

/// Identity and lifetime of a process kept by the persistent terminal host.
public struct TerminalPersistence: Equatable, Sendable {
    public enum CreationPolicy: Equatable, Sendable {
        case allowNewProcess
        /// Reattach a retained process, otherwise let the terminal launch locally.
        case existingProcessOnly
        /// Reattach only this already proven process. A missing or changed process must never
        /// fall back to a new CLI because it could duplicate a live thread writer.
        case requireExistingProcess
    }

    /// Stable per tile; a later start with the same key reattaches to the running process.
    public let key: String
    /// Retained for wire compatibility with older hosts. Current hosts never end detached sessions automatically.
    public let orphanGrace: TimeInterval
    public let creationPolicy: CreationPolicy
    /// Identity and command constraints checked both before and after host reopen.
    public let retainedProcess: RetainedTerminalProcess?
    /// Set when the process runs in the host of another Mac (ADR 0063); nil keeps it on this Mac.
    public let remote: TerminalRemoteHost?

    public init(
        key: String, orphanGrace: TimeInterval = 30 * 60,
        creationPolicy: CreationPolicy = .allowNewProcess,
        retainedProcess: RetainedTerminalProcess? = nil,
        remote: TerminalRemoteHost? = nil,
    ) {
        self.key = key
        self.orphanGrace = orphanGrace
        self.creationPolicy = creationPolicy
        self.retainedProcess = retainedProcess
        self.remote = remote
    }
}

/// The host of another Mac, reached through a local socket that a tunnel forwards (ADR 0063).
/// The launch configuration of such a process is already written for that Mac; this Mac only
/// shows it through a local stand-in that carries the same command line and folder.
public struct TerminalRemoteHost: Equatable, Sendable {
    /// Short name for logs and the tile, e.g. "BuildHost".
    public let name: String
    /// Local folder holding the forwarded `host.sock`.
    public let socketDirectory: String

    public init(name: String, socketDirectory: String) {
        self.name = name
        self.socketDirectory = socketDirectory
    }
}

/// Immutable proof collected before reattaching a retained CLI.
public struct RetainedTerminalProcess: Equatable, Sendable {
    public enum Provenance: Equatable, Sendable {
        case codex
        /// Complete argv already authorized by the composition root for this API account and conversation.
        /// The terminal adapter compares this in-memory snapshot without interpreting Claude's protocol.
        /// Requires a nonblank accountID and original resumedThreadID; neither may be inferred from argv.
        case claudeAPI(arguments: [String])
    }

    public let identity: TerminalProcessIdentity
    public let workingDirectory: String
    /// Codex's resumed thread must follow `resume`. Legacy local CLIs also prove their account.
    public let resumedThreadID: String
    public let accountID: String?
    public let provenance: Provenance

    public init(
        identity: TerminalProcessIdentity, workingDirectory: String, resumedThreadID: String,
        accountID: String? = nil, provenance: Provenance = .codex,
    ) {
        self.identity = identity
        self.workingDirectory = workingDirectory
        self.resumedThreadID = resumedThreadID
        self.accountID = accountID
        self.provenance = provenance
    }
}

private extension TerminalLaunchConfiguration {
    func validateArguments() throws {
        guard arguments.count <= Self.maximumArgumentCount else {
            throw TerminalError.tooManyArguments(arguments.count)
        }
        for (index, argument) in arguments.enumerated()
            where argument.contains("\0") || argument.utf8.count > Self.maximumArgumentBytes {
            throw TerminalError.invalidArgument(index)
        }
    }

    func validateEnvironment() throws {
        guard environment.count <= Self.maximumEnvironmentEntries else {
            throw TerminalError.environmentIsTooLarge
        }
        var totalBytes = 0
        for (key, value) in environment {
            guard !key.isEmpty, !key.contains("="), !key.contains("\0"),
                  key.utf8.count <= Self.maximumEnvironmentKeyBytes
            else {
                throw TerminalError.invalidEnvironmentKey(key)
            }
            guard !value.contains("\0"), value.utf8.count <= Self.maximumEnvironmentValueBytes else {
                throw TerminalError.invalidEnvironmentValue(key)
            }
            totalBytes += key.utf8.count + value.utf8.count + 2
            guard totalBytes <= Self.maximumEnvironmentBytes else {
                throw TerminalError.environmentIsTooLarge
            }
        }
    }
}
