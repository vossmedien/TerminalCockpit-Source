import CodexRuntime
import Foundation

/// The account app-servers kept the Codex build they started with until the next app start,
/// while tiles moved on after `codex update`. They move too; each server compares its own build.
@MainActor
enum CockpitCodexAppServerUpdates {
    static var lastCheck: Date?

    static func checkIsDue(now: Date) -> Bool {
        guard lastCheck.map({ now.timeIntervalSince($0) >= CockpitCodexUpdates.checkInterval }) ?? true
        else { return false }
        lastCheck = now
        return true
    }
}

extension CockpitRootView {
    func moveAppServersToCurrentCodex(now: Date = Date()) async {
        guard CockpitCodexAppServerUpdates.checkIsDue(now: now) else { return }
        let environment = ProcessInfo.processInfo.environment
        guard let current = await Task.detached(priority: .utility, operation: {
            CodexSelfUpdate.currentExecutablePath(environment: environment)
        }).value else { return }
        let count = await accountController.moveAppServers(to: URL(fileURLWithPath: current))
        guard count.moved + count.busy > 0 else { return }
        let release = CodexSelfUpdate.release(of: current) ?? "?"
        CockpitOrchestrationLog.logger.notice(
            "codex app-servers to \(release, privacy: .public): \(count.moved) moved, \(count.busy) connecting",
        )
    }
}
