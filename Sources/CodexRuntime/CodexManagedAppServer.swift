import Darwin
import Foundation

/// A shared backend for explicitly attached CLI frontends, scoped to one existing account profile.
/// Stopping the coordinator does not stop this backend; close it only after its terminals close.
public actor CodexManagedAppServer {
    public nonisolated let hostProcessKey: String?
    public nonisolated let isPersistent: Bool
    let localRuntimeIdentifier = UUID().uuidString

    public var runtimeIdentifier: String {
        get async {
            if let persistent {
                return await persistent.runtimeIdentifier
            }
            return localRuntimeIdentifier
        }
    }

    let executableURL: URL
    let profile: CodexRuntimeProfile
    let localSpawnCallbacks: CodexLocalSpawnCallbackProvider?
    private let persistent: CodexPersistentAppServer?
    var process: Process?
    var files: CodexManagedServerFiles?
    private var connection: CodexManagedServerEndpoint?
    private var launchTask: Task<CodexManagedServerEndpoint, Error>?
    var stopTask: Task<Bool, Never>?
    var generation = 0
    var output: CodexManagedServerOutput?
    var processIdentity: CodexManagedProcessIdentity?
    var localSpawnOutcomeUnconfirmed = false
    var localSpawnPending = false
    var localSpawnAttempt = 0

    /// The original reservation must be reconciled before another generation can be constructed.
    public var hasUnresolvedLocalSpawn: Bool {
        localSpawnOutcomeUnconfirmed
    }

    public var hasPendingLocalSpawn: Bool {
        localSpawnPending
    }

    public init(
        executableURL: URL, profile: CodexRuntimeProfile,
        persistenceScope: String? = nil, host: (any CodexServerProcessHosting)? = nil,
        localSpawnCallbacks: CodexLocalSpawnCallbackProvider? = nil,
        persistentHostStartAdmission: CodexHostStartAdmissionProvider? = nil,
    ) {
        self.executableURL = executableURL
        self.profile = profile
        self.localSpawnCallbacks = localSpawnCallbacks
        if let persistenceScope, let host {
            let persistent = CodexPersistentAppServer(
                scope: persistenceScope, executable: executableURL, profile: profile, host: host,
                persistentHostStartAdmission: persistentHostStartAdmission,
            )
            self.persistent = persistent
            hostProcessKey = persistent.hostProcessKey
            isPersistent = true
        } else {
            persistent = nil
            hostProcessKey = nil
            isPersistent = false
        }
    }

    public func endpoint() async throws -> CodexManagedServerEndpoint {
        if let persistent {
            return try await persistent.endpoint()
        }
        guard stopTask == nil else { throw CodexManagedServerError.unavailable }
        if let connection, process?.isRunning == true {
            return connection
        }
        if let launchTask {
            return try await launchTask.value
        }
        if process != nil {
            _ = await stop()
        }
        let expectedGeneration = generation
        let task = Task { try await launch() }
        launchTask = task
        do {
            let endpoint = try await task.value
            guard generation == expectedGeneration, process?.isRunning == true else { throw CancellationError() }
            launchTask = nil
            connection = endpoint
            return endpoint
        } catch {
            if generation == expectedGeneration {
                launchTask = nil
                await stop()
            }
            throw error
        }
    }

    /// Connects only to a persistent process whose recorded identity is still live.
    /// This never invokes the host's launch operation.
    public func existingEndpoint() async throws -> CodexManagedServerEndpoint {
        guard let persistent else { throw CodexManagedServerError.unavailable }
        return try await persistent.existingEndpoint()
    }

    public var isRunning: Bool {
        get async {
            if let persistent {
                return await persistent.isRunning
            }
            return process?.isRunning == true
        }
    }

    /// Read-only existing state; observing an unstarted server never starts it.
    public func observeExistingProcess() async -> CodexServerProcessObservation {
        if let persistent {
            return await persistent.observeExistingProcess()
        }
        return .capture(
            processIdentity, runtimeIdentifier: localRuntimeIdentifier, isPersistent: false,
            revision: generation, transitioning: launchTask != nil || stopTask != nil,
        )
    }

    /// App shutdown and failed client reconnection release a persistent controller without
    /// ending native work. Coordinator/summary servers retain their previous stop behavior.
    public func release() async {
        if let persistent {
            await persistent.detach()
        } else {
            _ = await stop()
        }
    }

    @discardableResult
    public func stop(
        expectedRevision: Int? = nil, authorizeAfterRootExit: Bool = false,
        authorize: @escaping @Sendable () async throws -> Bool = { true },
    ) async -> Bool {
        guard await (try? authorize()) == true else { return false }
        if let persistent {
            return await persistent.stop(
                expectedRevision: expectedRevision, authorizeAfterRootExit: authorizeAfterRootExit,
                authorize: authorize,
            )
        }
        if let expectedRevision, generation != expectedRevision || stopTask != nil {
            return false
        }
        if let stopTask {
            return await stopTask.value
        }
        generation += 1
        launchTask?.cancel()
        launchTask = nil
        connection = nil
        let task = Task { await terminateOwnedProcess(strict: authorizeAfterRootExit, authorize: authorize) }
        stopTask = task
        let result = await task.value
        stopTask = nil
        return result
    }

    func authorizesSleepStop(
        _ expected: CodexServerProcessObservation,
        root: CodexManagedProcessIdentity,
    ) async -> Bool {
        if let persistent {
            return await persistent.authorizesSleepStop(expected, root: root)
        }
        return expected.runtimeIdentifier == localRuntimeIdentifier && processIdentity == root
            && launchTask == nil && process?.processIdentifier == root.pid
            && (generation == expected.revision || (stopTask != nil && generation == expected.revision + 1))
    }

    private func authorizeTermination(_ identity: CodexManagedProcessIdentity, generation expected: Int) -> Bool {
        generation == expected && processIdentity == identity && process?.processIdentifier == identity.pid
    }

    private func terminateOwnedProcess(
        strict: Bool, authorize: @escaping @Sendable () async throws -> Bool,
    ) async -> Bool {
        guard let process else { return true }
        if process.isRunning {
            guard let identity = processIdentity else { return false }
            let expected = generation
            guard await NativeProcessTermination.stop(
                processIdentifier: identity.pid,
                expectedRevision: NativeProcessRevision.identifier(for: identity),
                authorizeAfterRootExit: strict,
                authorize: { [weak self] in
                    guard let self else { return false }
                    guard try await authorize() else { return false }
                    return await authorizeTermination(identity, generation: expected)
                },
            ) else { return false }
        }
        guard !process.isRunning else { return false }
        self.process = nil
        processIdentity = nil
        output?.closeWriter()
        output = nil
        files?.remove()
        files = nil
        return true
    }
}

public extension CodexManagedAppServer {
    /// Call only after native start/resume configuration and its permission/account echoes were validated.
    /// The required identifier is the validated RPC connection's generation, never a requested one.
    func recordCoordinationConfiguration(
        configuration: Data, accountID: String, sessionID: String, threadID: String,
        workingDirectory: URL, runtimeIdentifier: String,
    ) async throws {
        try await persistent?.recordCoordinationConfiguration(
            configuration: configuration, accountID: accountID, sessionID: sessionID, threadID: threadID,
            workingDirectory: workingDirectory, runtimeIdentifier: runtimeIdentifier,
        )
    }

    /// A saved role proof complements, but never substitutes for, fresh native permission echoes.
    func confirmsCoordinationConfiguration(
        configuration: Data, accountID: String, sessionID: String, threadID: String,
        workingDirectory: URL, runtimeIdentifier: String,
    ) async throws -> Bool {
        try await persistent?.confirmsCoordinationConfiguration(
            configuration: configuration, accountID: accountID, sessionID: sessionID, threadID: threadID,
            workingDirectory: workingDirectory, runtimeIdentifier: runtimeIdentifier,
        ) ?? false
    }

    func invalidateCoordinationConfiguration(runtimeIdentifier: String) async throws {
        try await persistent?.invalidateCoordinationConfiguration(runtimeIdentifier: runtimeIdentifier)
    }
}
