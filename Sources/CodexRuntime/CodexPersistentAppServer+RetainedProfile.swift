import Foundation

extension CodexPersistentAppServer {
    struct RetainedLaunch {
        let record: CodexPersistentServerRecord?
        let token: String
        let executable: URL
        let existing: Int32?
    }

    /// The token for this launch, adopting a retained backend only when its saved profile matches.
    func retainedLaunch(store: CodexPersistentServerStore, existing: Int32?) async throws -> RetainedLaunch {
        let record = existing == nil ? nil : try store.record()
        // A CLI update changes the preferred executable while a retained backend still runs
        // the original binary. Bind its saved configuration to that original process; new
        // backends continue to use the current executable.
        let attachedExecutable = record.map { URL(fileURLWithPath: $0.identity.executable) } ?? executable
        do {
            let token = try store.launchToken(
                executable: attachedExecutable, profile: profile, processExists: existing != nil,
            )
            return RetainedLaunch(record: record, token: token, executable: attachedExecutable, existing: existing)
        } catch CodexManagedServerError.unavailable where existing != nil {
            guard let record, record.identity.pid == existing, store.hasValidToken,
                  await stopMismatchedRetained(record.identity, store: store) else {
                throw CodexManagedServerError.unavailable
            }
            let token = try store.launchToken(executable: executable, profile: profile, processExists: false)
            return RetainedLaunch(record: nil, token: token, executable: executable, existing: nil)
        }
    }

    private func stopMismatchedRetained(
        _ identity: CodexManagedProcessIdentity, store: CodexPersistentServerStore,
    ) async -> Bool {
        guard await NativeProcessTermination.stop(
            processIdentifier: identity.pid,
            expectedRevision: NativeProcessRevision.identifier(for: identity),
            authorize: { true },
        ) else { return false }
        let released = await (try? HostExitSettling.isReleased {
            try await host.processIdentifier(for: store.key)
        }) == true
        guard released else { return false }
        store.removeConnection()
        return true
    }
}
