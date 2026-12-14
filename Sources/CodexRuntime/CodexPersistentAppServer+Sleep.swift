import Foundation

/// Shared by explicit close and resource sleep; the original host/PID/birth authority remains required.
extension CodexPersistentAppServer {
    func adoptStopTarget(generation expected: Int, authorize: @Sendable () async throws -> Bool) async throws -> Bool {
        guard try await authorize() else { throw CancellationError() }
        let target = try await CodexPersistentStopTarget.resolve(
            scope: scope, profile: profile, host: host, store: store, controller: controller, identity: identity,
        )
        guard try await authorize(), stopping, generation == expected else { throw CancellationError() }
        guard let target else {
            identity = nil
            detachConnection()
            return false
        }
        store = target.store
        controller = target.controller
        identity = target.identity
        return true
    }

    func authorizesSleepStop(_ expected: CodexServerProcessObservation, root: CodexManagedProcessIdentity) -> Bool {
        expected.runtimeIdentifier == runtimeIdentifier && identity == root && !detaching && pending == nil
            && (generation == expected.revision || (stopping && generation == expected.revision + 1))
    }

    func terminateStopTarget(
        _ identity: CodexManagedProcessIdentity, strict: Bool,
        authorize: @escaping @Sendable () async throws -> Bool,
    ) async -> Bool {
        let expected = generation
        if !NativeProcessDescendantTermination.isGone(identity) {
            guard await NativeProcessTermination.stop(
                processIdentifier: identity.pid,
                expectedRevision: NativeProcessRevision.identifier(for: identity),
                authorizeAfterRootExit: strict,
                authorize: { [weak self] in
                    guard let self else { return false }
                    guard try await authorize() else { return false }
                    return try await authorizeStop(identity, generation: expected, authorize: authorize)
                },
            ) else { return false }
        }
        return NativeProcessDescendantTermination.isGone(identity)
    }

    func authorizeStop(
        _ identity: CodexManagedProcessIdentity, generation expected: Int,
        authorize: @Sendable () async throws -> Bool,
    ) async throws -> Bool {
        guard stopping, generation == expected, self.identity == identity, controller != nil, let store else {
            return false
        }
        try await CodexPersistentStopTarget.validate(
            pid: host.processIdentifier(for: store.key), identity: identity, store: store, profile: profile,
        )
        guard try await authorize() else { return false }
        return stopping && generation == expected && self.identity == identity && controller != nil
    }
}
