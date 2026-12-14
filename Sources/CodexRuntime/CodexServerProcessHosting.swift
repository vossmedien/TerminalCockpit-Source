import Foundation

/// Host-owned process launch. The account profile constructs the complete environment;
/// a host must not inherit another account's credentials or modify the launch configuration.
public struct CodexServerProcessLaunch: Sendable {
    public let key: String
    public let executable: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let directory: URL
    public let orphanGrace: TimeInterval

    public init(
        key: String, executable: URL, arguments: [String], environment: [String: String],
        directory: URL, orphanGrace: TimeInterval = 30 * 60,
    ) {
        self.key = key
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
        self.orphanGrace = orphanGrace
    }
}

/// Detaching the diagnostic stream leaves the process owned by the host. Explicit stop
/// remains a separate, identity-checked operation; dropping a UI client must never stop work.
public struct CodexServerProcessLease: Sendable {
    public let processIdentifier: Int32
    public let reattached: Bool
    public let output: AsyncStream<Data>
    public let detach: @Sendable () -> Void

    public init(
        processIdentifier: Int32, reattached: Bool, output: AsyncStream<Data>,
        detach: @escaping @Sendable () -> Void,
    ) {
        self.processIdentifier = processIdentifier
        self.reattached = reattached
        self.output = output
        self.detach = detach
    }
}

/// Injected by composition. CodexRuntime knows neither the terminal renderer nor its socket
/// protocol, so a persistent process uses the same account/runtime policy as a local process.
public protocol CodexServerProcessHosting: Sendable {
    func processIdentifier(for key: String) async throws -> Int32?
    /// Attach must never spawn if the observed process has exited or changed.
    func attach(key: String, processIdentifier: Int32) async throws -> CodexServerProcessLease
    func open(_ launch: CodexServerProcessLaunch) async throws -> CodexServerProcessLease
}

/// Composition supplies this only for a new persistent process. It is the one admitted
/// host-open operation for an already-reserved native start; reattaching never invokes it.
public typealias CodexPersistentHostStartAdmission = @Sendable (
    CodexServerProcessLaunch,
) async throws -> CodexServerProcessLease

/// The provider receives one fresh backend generation and returns the operation that owns
/// its original admission receipt. CodexRuntime intentionally knows no host ticket type.
public typealias CodexHostStartAdmissionProvider = @Sendable (
    String,
) async throws -> CodexPersistentHostStartAdmission

/// Lets composition install the native host admission bridge without adding its transport
/// dependency to orchestration feature contracts.
public protocol CodexHostStartAdmissionConfiguring: Sendable {
    func configurePersistentHostStartAdmission(
        _ provider: @escaping CodexHostStartAdmissionProvider,
    ) async
}

/// Composition can bridge an existing host client without making the runtime depend on
/// its transport or renderer modules. The lookup must not spawn or alter any process.
public struct CodexServerProcessHost: CodexServerProcessHosting {
    private let lookup: @Sendable (String) async throws -> Int32?
    private let attachment: @Sendable (String, Int32) async throws -> CodexServerProcessLease
    private let launch: @Sendable (CodexServerProcessLaunch) async throws -> CodexServerProcessLease

    public init(
        lookup: @escaping @Sendable (String) async throws -> Int32?,
        attach: @escaping @Sendable (String, Int32) async throws -> CodexServerProcessLease,
        launch: @escaping @Sendable (CodexServerProcessLaunch) async throws -> CodexServerProcessLease,
    ) {
        self.lookup = lookup
        attachment = attach
        self.launch = launch
    }

    public func processIdentifier(for key: String) async throws -> Int32? {
        try await lookup(key)
    }

    public func open(_ request: CodexServerProcessLaunch) async throws -> CodexServerProcessLease {
        try await launch(request)
    }

    public func attach(key: String, processIdentifier: Int32) async throws -> CodexServerProcessLease {
        try await attachment(key, processIdentifier)
    }
}
