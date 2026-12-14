import Foundation

/// Read-only adoption for explicit stop. Never opens a terminal attachment or starts a process.
struct CodexPersistentStopTarget: Sendable {
    let store: CodexPersistentServerStore
    let controller: CodexRuntimeControlLock
    let identity: CodexManagedProcessIdentity

    static func resolve(
        scope: String, profile: CodexRuntimeProfile, host: any CodexServerProcessHosting,
        store existingStore: CodexPersistentServerStore?, controller existingLock: CodexRuntimeControlLock?,
        identity knownIdentity: CodexManagedProcessIdentity?,
    ) async throws -> Self? {
        let key = CodexPersistentServerStore.runtimeIdentifier(scope: scope)
        // A just-ended server stays host-listed until reaped; a repeated close must not fail on it.
        let pid = try await HostExitSettling.processIdentifier { try await host.processIdentifier(for: key) }
        let store = try selectStore(scope: scope, profile: profile, pid: pid, existingStore: existingStore)
        let controller = try existingLock ?? CodexRuntimeControlLock(directory: store.directory)
        let identity = try knownIdentity ?? savedIdentity(store: store, pid: pid, profile: profile)
        guard let identity else {
            guard pid == nil else { throw CodexManagedServerError.unavailable }
            withExtendedLifetime(controller) { store.removeConnection() }
            return nil
        }
        try validate(pid: pid, identity: identity, store: store, profile: profile)
        return Self(store: store, controller: controller, identity: identity)
    }

    private static func selectStore(
        scope: String, profile: CodexRuntimeProfile, pid: Int32?,
        existingStore: CodexPersistentServerStore?,
    ) throws -> CodexPersistentServerStore {
        if let existingStore {
            return existingStore
        }
        let current = try CodexPersistentServerStore(scope: scope)
        guard let pid, !current.hasConnectionMetadata else { return current }
        let legacyRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let legacy = try CodexPersistentServerStore(scope: scope, root: legacyRoot, createDirectory: false)
        guard !legacy.hasConnectionMetadata,
              CodexPersistentOrphanInspection.identity(pid: pid, store: legacy, profile: profile) != nil else {
            return current
        }
        // The exact live argv and account paths authorize only an explicit stop. Recreate the
        // private lock directory; never recreate a token or attach to the orphaned endpoint.
        return try CodexPersistentServerStore(scope: scope, root: legacyRoot)
    }

    static func validate(
        pid: Int32?, identity: CodexManagedProcessIdentity,
        store: CodexPersistentServerStore, profile: CodexRuntimeProfile,
    ) throws {
        guard let pid else { return }
        guard pid == identity.pid else { throw CodexManagedServerError.unavailable }
        if let actual = CodexManagedProcessIdentity.capture(pid), actual != identity {
            throw CodexManagedServerError.unavailable
        }
        if !NativeProcessDescendantTermination.isGone(identity), !store.hasConnectionMetadata {
            guard CodexPersistentOrphanInspection.identity(pid: pid, store: store, profile: profile) == identity else {
                throw CodexManagedServerError.unavailable
            }
        }
    }

    private static func savedIdentity(
        store: CodexPersistentServerStore, pid: Int32?, profile: CodexRuntimeProfile,
    ) throws -> CodexManagedProcessIdentity? {
        guard let record = try store.record() else {
            guard let pid else { return nil }
            guard !store.hasConnectionMetadata else { throw CodexManagedServerError.unavailable }
            try profile.validateForReadOnlyUse()
            guard let identity = CodexPersistentOrphanInspection.identity(pid: pid, store: store, profile: profile)
            else { throw CodexManagedServerError.unavailable }
            return identity
        }
        guard CodexManagedProcessIdentity.capture(record.identity.pid) == record.identity else {
            guard pid == nil else { throw CodexManagedServerError.unavailable }
            return nil
        }
        // A retained server may use the previous native Codex version. Its saved executable,
        // together with the current account/profile binding, validates that original launch.
        do {
            _ = try store.retainedLaunchProfile(
                executable: URL(fileURLWithPath: record.identity.executable), requested: profile,
            )
        } catch {
            // A server an earlier app bundle launched ("Terminal Cockpit 1659.app") carries that bundle's
            // helper path in its configuration, which the current profile no longer reproduces: ten dead
            // tiles could not close (25.10.2026, "restart lock remains"). For a stop only, the live
            // invocation proves the server is this store's: own uid, `codex app-server`, this store's
            // token file and the account's CODEX_HOME, with the recorded process identity.
            guard CodexPersistentOrphanInspection.identity(
                pid: record.identity.pid, store: store, profile: profile,
            ) == record.identity else { throw error }
        }
        return record.identity
    }
}
