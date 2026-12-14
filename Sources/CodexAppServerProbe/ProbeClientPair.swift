import CodexAppServerClient
import CodexRuntime
import Foundation

struct ProbeClientPair: Sendable {
    static let processReapingError = CodexAppServerError.invalidMessage("app_server_process_not_reaped")

    let source: CodexAppServerClient
    let target: CodexAppServerClient

    static func connect(
        executable: URL,
        executableIdentity: CodexExecutableIdentity,
        sourceProfile: CodexRuntimeProfile,
        targetProfile: CodexRuntimeProfile,
    ) async throws -> Self {
        let source = try await ProfileProbe.connect(
            executable: executable,
            executableIdentity: executableIdentity,
            profile: sourceProfile,
        )
        do {
            let target = try await ProfileProbe.connect(
                executable: executable,
                executableIdentity: executableIdentity,
                profile: targetProfile,
            )
            return Self(source: source, target: target)
        } catch {
            guard await source.stop() else { throw processReapingError }
            throw error
        }
    }

    func stop() async -> Bool {
        async let sourceStopped = source.stop()
        async let targetStopped = target.stop()
        let stopped = await (sourceStopped, targetStopped)
        return stopped.0 && stopped.1
    }
}
