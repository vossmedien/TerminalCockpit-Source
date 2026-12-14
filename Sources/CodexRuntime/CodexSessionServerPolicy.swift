import Foundation

/// Start policy is separate from retained discovery. Turning new persistence off must neither
/// duplicate a retained native server nor make its explicit close unreachable.
public enum CodexSessionServerPolicy {
    public enum RetainedProcessState: Equatable, Sendable {
        case absent
        case present(CodexServerProcessObservation.Identity)
        case unknown
    }

    /// Reads the original scope only; no server construction, endpoint, attach or metadata writes.
    public static func retainedProcessState(
        scope: String, lookup: @Sendable (String) async throws -> Int32?,
    ) async -> RetainedProcessState {
        await retainedProcessState(scope: scope, root: nil, lookup: lookup)
    }

    static func retainedProcessState(
        scope: String, root: URL?, lookup: @Sendable (String) async throws -> Int32?,
    ) async -> RetainedProcessState {
        do {
            let key = CodexPersistentServerStore.runtimeIdentifier(scope: scope)
            let pid = try await HostExitSettling.processIdentifier { try await lookup(key) }
            try Task.checkCancellation()
            let store = try CodexPersistentServerStore(scope: scope, root: root, createDirectory: false)
            return try store.existingProcess(hostPID: pid)
        } catch { return .unknown }
    }

    public static func prepare(
        executable: URL, profile: CodexRuntimeProfile, scope: String,
        host: any CodexServerProcessHosting,
        persistNewProcess: @Sendable () -> Bool,
        localSpawnCallbacks: CodexLocalSpawnCallbackProvider? = nil,
        persistentHostStartAdmission: CodexHostStartAdmissionProvider? = nil,
    ) async throws -> CodexManagedAppServer {
        let key = CodexPersistentServerStore.runtimeIdentifier(scope: scope)
        let hostPID = try await host.processIdentifier(for: key)
        let store = try CodexPersistentServerStore(scope: scope)
        let retained = try store.hasLiveRecordedProcess()
        // An unavailable/ambiguous host lookup throws above. A live receipt without a host
        // stays on the existing persistent path and fails safely rather than launching locally.
        let persists = hostPID != nil || retained || persistNewProcess()
        return CodexManagedAppServer(
            executableURL: executable, profile: profile,
            persistenceScope: persists ? scope : nil, host: persists ? host : nil,
            localSpawnCallbacks: localSpawnCallbacks,
            persistentHostStartAdmission: persistentHostStartAdmission,
        )
    }

    /// Closing uses the private native receipt independently of the preference for new starts.
    /// Construction and stop never call endpoint, open or attach.
    public static func stopRetained(
        executable: URL, profile: CodexRuntimeProfile, scope: String, host: any CodexServerProcessHosting,
    ) async -> Bool {
        let server = CodexManagedAppServer(
            executableURL: executable, profile: profile, persistenceScope: scope, host: host,
        )
        return await server.stop()
    }
}
