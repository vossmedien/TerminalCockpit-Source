import Darwin
import Foundation

/// One account/session's host-owned backend. Detach preserves it; explicit stop requires
/// its native PID/start/executable identity and exclusive controller ownership.
actor CodexPersistentAppServer {
    nonisolated let hostProcessKey: String
    var runtimeIdentifier: String {
        identity.map { CodexPersistentServerStore.instanceIdentifier(key: hostProcessKey, identity: $0) }
            ?? hostProcessKey
    }

    let scope: String
    let executable: URL
    let profile: CodexRuntimeProfile
    let host: any CodexServerProcessHosting
    let persistentHostStartAdmission: CodexHostStartAdmissionProvider?
    var store: CodexPersistentServerStore?
    var controller: CodexRuntimeControlLock?
    var lease: CodexServerProcessLease?
    var identity: CodexManagedProcessIdentity?
    var connection: CodexManagedServerEndpoint?
    var pending: Task<CodexManagedServerEndpoint, Error>?
    private var reader: Task<Void, Never>?
    private var prefix = Data()
    var stopping = false
    var detaching = false
    var generation = 0

    init(
        scope: String, executable: URL, profile: CodexRuntimeProfile,
        host: any CodexServerProcessHosting,
        persistentHostStartAdmission: CodexHostStartAdmissionProvider? = nil,
    ) {
        self.scope = scope
        self.executable = executable
        self.profile = profile
        self.host = host
        self.persistentHostStartAdmission = persistentHostStartAdmission
        hostProcessKey = CodexPersistentServerStore.runtimeIdentifier(scope: scope)
    }

    deinit {
        reader?.cancel()
        lease?.detach()
    }

    var isRunning: Bool {
        identity.map { CodexManagedProcessIdentity.capture($0.pid) == $0 } ?? false
    }

    func endpoint() async throws -> CodexManagedServerEndpoint {
        guard !stopping, !detaching else { throw CodexManagedServerError.unavailable }
        if let connection, lease != nil, isRunning {
            return connection
        }
        let expectedGeneration = generation
        let task: Task<CodexManagedServerEndpoint, Error>
        if let pending {
            task = pending
        } else {
            detachConnection()
            if !isRunning {
                identity = nil
            }
            task = Task { try await launch() }
            pending = task
        }
        do {
            let endpoint = try await task.value
            guard generation == expectedGeneration, !stopping, !detaching, lease != nil, isRunning else {
                throw CancellationError()
            }
            pending = nil
            connection = endpoint
            return endpoint
        } catch {
            if generation == expectedGeneration {
                generation += 1
                pending = nil
                detachConnection()
            }
            throw error
        }
    }

    func detach() async {
        guard !detaching, !stopping else { return }
        detaching = true
        generation += 1
        defer { detaching = false }
        pending?.cancel()
        _ = try? await pending?.value
        pending = nil
        detachConnection()
    }

    @discardableResult
    func stop(
        expectedRevision: Int? = nil, authorizeAfterRootExit: Bool = false,
        authorize: @escaping @Sendable () async throws -> Bool = { true },
    ) async -> Bool {
        guard !stopping else { return false }
        guard await (try? authorize()) == true, !stopping else { return false }
        if let expectedRevision, generation != expectedRevision {
            return false
        }
        stopping = true
        generation += 1
        let expected = generation
        defer { stopping = false }
        pending?.cancel()
        _ = try? await pending?.value
        pending = nil
        do {
            guard try await adoptStopTarget(generation: expected, authorize: authorize) else { return true }
        } catch { return false }
        guard let identity, let store else { return false }
        guard await terminateStopTarget(identity, strict: authorizeAfterRootExit, authorize: authorize)
        else { return false }
        do {
            try await CodexPersistentStopTarget.validate(
                pid: host.processIdentifier(for: store.key), identity: identity, store: store, profile: profile,
            )
        } catch { return false }
        guard await (try? authorize()) == true, stopping, generation == expected, controller != nil,
              self.identity == identity, NativeProcessDescendantTermination.isGone(identity) else { return false }
        store.removeConnection()
        self.identity = nil
        detachConnection()
        return true
    }

    func detachConnection() {
        reader?.cancel()
        reader = nil
        lease?.detach()
        lease = nil
        connection = nil
        controller = nil
        prefix = Data()
    }

    private func launch() async throws -> CodexManagedServerEndpoint {
        try profile.prepare()
        let store = try CodexPersistentServerStore(scope: scope)
        self.store = store
        controller = try CodexRuntimeControlLock(directory: store.directory)
        var existing = try await host.processIdentifier(for: store.key)
        guard try existing != nil || !(store.hasLiveRecordedProcess()) else {
            throw CodexManagedServerError.unavailable
        }
        if existing != nil {
            try store.requireRetainedConnectionMetadata(requireRecord: false)
        }
        let retained = try await retainedLaunch(store: store, existing: existing)
        let record = retained.record, token = retained.token, attachedExecutable = retained.executable
        existing = retained.existing
        let executableIdentity = try CodexExecutableIdentity.capture(attachedExecutable)
        try executableIdentity.validate(attachedExecutable)
        let lease = try await openLease(store: store, existing: existing)
        self.lease = lease
        let identity = try await processIdentity(for: lease, executable: attachedExecutable)
        guard
            existing.map({ $0 == identity.pid && lease.reattached }) ?? !lease.reattached else {
            throw CodexManagedServerError.unavailable
        }
        if let record {
            guard record.identity == identity else { throw CodexManagedServerError.unavailable }
        }
        self.identity = identity
        startReader(lease, identity: identity)
        try Task.checkCancellation()
        if let record {
            return CodexManagedServerEndpoint(
                url: record.url, bearerToken: token, runtimeIdentifier: record.runtimeIdentifier,
            )
        }
        let endpoint = try await awaitAnnouncement(token: token)
        try store.save(identity: identity, endpoint: endpoint)
        return endpoint
    }

    func startReader(_ lease: CodexServerProcessLease, identity: CodexManagedProcessIdentity) {
        reader?.cancel()
        prefix = Data()
        let expectedGeneration = generation
        reader = Task { [weak self] in
            for await bytes in lease.output {
                guard !Task.isCancelled else { return }
                await self?.append(bytes, identity: identity, generation: expectedGeneration)
            }
        }
    }

    private func append(_ bytes: Data, identity: CodexManagedProcessIdentity, generation: Int) {
        guard self.identity == identity, self.generation == generation else { return }
        prefix.append(bytes.prefix(max(0, 8191 - prefix.count)))
    }

    private func awaitAnnouncement(token: String) async throws -> CodexManagedServerEndpoint {
        for _ in 0 ..< 100 {
            try Task.checkCancellation()
            guard isRunning else { throw CodexManagedServerError.unavailable }
            if let endpoint = try CodexManagedServerFiles.endpoint(
                announcement: prefix, bearerToken: token, runtimeIdentifier: runtimeIdentifier,
            ) {
                return endpoint
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CodexManagedServerError.invalidAnnouncement
    }
}

private extension CodexPersistentAppServer {
    func openLease(store: CodexPersistentServerStore, existing: Int32?) async throws -> CodexServerProcessLease {
        if let existing {
            return try await host.attach(key: store.key, processIdentifier: existing)
        }
        let request = try launchRequest(store: store)
        if let persistentHostStartAdmission {
            // The host begins this ticket at open. A fresh generation prevents a later reconnect
            // from inheriting an earlier receipt; endpoint() keeps one pending launch per server.
            let admission = try await persistentHostStartAdmission("\(UUID().uuidString)/1")
            return try await admission(request)
        }
        return try await host.open(request)
    }

    func launchRequest(store: CodexPersistentServerStore) throws -> CodexServerProcessLaunch {
        var environment = try profile.appServerEnvironment(executable: executable, privateDirectory: store.directory)
        environment["NO_COLOR"] = "1"
        environment["TERM"] = "dumb"
        return CodexServerProcessLaunch(
            key: store.key, executable: executable,
            arguments: ["app-server"] + profile.arguments + [
                "--listen", "ws://127.0.0.1:0", "--ws-auth", "capability-token",
                "--ws-token-file", store.tokenURL.path,
            ],
            // A remote CLI can outlive the app for arbitrarily long work. The finite maximum
            // disables the host's orphan deadline; the identity-checked explicit stop still ends it.
            environment: environment, directory: profile.homeDirectory,
            orphanGrace: .greatestFiniteMagnitude,
        )
    }
}
