import Foundation

extension CodexPersistentAppServer {
    /// The cold-reconnect path may attach only an exact recorded backend; it never opens one.
    func existingEndpoint() async throws -> CodexManagedServerEndpoint {
        guard !stopping, !detaching else { throw CodexManagedServerError.unavailable }
        if let connection, lease != nil, isRunning {
            return connection
        }
        guard pending == nil else { throw CodexManagedServerError.unavailable }
        let expectedGeneration = generation
        let task = Task { try await launchExisting() }
        pending = task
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

    private func launchExisting() async throws -> CodexManagedServerEndpoint {
        try profile.validateForReadOnlyUse()
        let store = try CodexPersistentServerStore(scope: scope, createDirectory: false)
        let controller = try CodexRuntimeControlLock(directory: store.directory)
        let existing = try await host.processIdentifier(for: store.key)
        guard let existing else { throw CodexManagedServerError.unavailable }
        try store.requireRetainedConnectionMetadata()
        guard let record = try store.record() else { throw CodexManagedServerError.unavailable }
        self.store = store
        self.controller = controller
        let executable = URL(fileURLWithPath: record.identity.executable)
        let executableIdentity = try CodexExecutableIdentity.capture(executable)
        let token = try store.retainedLaunchProfile(executable: executable, requested: profile).token
        try executableIdentity.validate(executable)
        let lease = try await host.attach(key: store.key, processIdentifier: existing)
        self.lease = lease
        let identity = try await processIdentity(for: lease, executable: executable)
        guard lease.reattached, identity == record.identity else { throw CodexManagedServerError.unavailable }
        self.identity = identity
        startReader(lease, identity: identity)
        return .init(url: record.url, bearerToken: token, runtimeIdentifier: record.runtimeIdentifier)
    }
}
