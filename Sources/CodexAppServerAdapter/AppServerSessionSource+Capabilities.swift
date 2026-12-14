import CodexAPI
import CodexRuntime

extension AppServerSessionSource: SessionRuntimeCapabilityReading {
    public func runtimeCapabilities() async throws -> SessionRuntimeCapabilitySnapshot {
        let executable = executableURL
        let identity = try CodexExecutableIdentity.capture(executable)
        let snapshot = try await capabilityCache.snapshot(account: account, executable: executable)
        try Task.checkCancellation()
        guard executable.standardizedFileURL == executableURL.standardizedFileURL else {
            throw CodexExecutableIdentityError.changed
        }
        try identity.validate(executableURL)
        return snapshot
    }
}
