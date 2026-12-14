import CodexAppServerClient
import CodexRuntime
import Foundation

public enum AppServerMove: Sendable {
    case unchanged, moved, busy
}

public extension AppServerSessionSource {
    static let drainLimit = 120

    var executablePath: String {
        executableURL.path
    }

    /// Moves to another Codex build. The running app-server leaves the source at once, so every new
    /// request starts the new build; it stops once its open requests are answered, at the latest
    /// after a minute. `busy` only while a connection is being made; the caller tries again later.
    func move(to executable: URL) async -> AppServerMove {
        guard executable != executableURL else { return .unchanged }
        guard connectionTask == nil else { return .busy }
        executableURL = executable
        lifecycleRunner = CodexSessionLifecycleCommandRunner(
            executableURL: executable, profile: profile, executor: processExecutor,
        )
        if let old = client {
            client = nil
            Task { await Self.drainAndStop(old) }
        }
        return .moved
    }

    private static func drainAndStop(_ client: CodexAppServerClient) async {
        for _ in 0 ..< drainLimit where await client.hasOpenRequests() {
            try? await Task.sleep(for: .milliseconds(500))
        }
        await client.stop()
    }
}
