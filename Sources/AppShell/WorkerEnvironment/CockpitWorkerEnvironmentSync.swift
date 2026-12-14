import AccountFeature
import Foundation

/// Keeps the `gh` access of managed account homes current (TC#122): at the first maintenance pass and
/// then every ten minutes, so a new account or a moved `gh` is covered without a restart.
@MainActor
enum CockpitWorkerEnvironmentSync {
    static let interval: TimeInterval = 10 * 60
    private static var lastRun: Date?

    static func isDue(now: Date) -> Bool {
        lastRun.map { now.timeIntervalSince($0) >= interval } ?? true
    }

    static func noteRun(at now: Date) {
        lastRun = now
    }

    /// The Cockpit's own folder for worker tools, beside its other application support data.
    static var shimDirectory: URL {
        OpenCodeSessionSupport.applicationSupport.appending(path: "WorkerTools/bin", directoryHint: .isDirectory)
    }
}

extension CockpitRootView {
    /// Every home a tile runs with that is not the user's own: Codex homes of isolated accounts,
    /// OpenCode account homes and isolated Antigravity homes. The connected local login already runs
    /// with the user's HOME.
    func managedWorkerHomes() -> [URL] {
        let codex = accountController.accounts.filter { $0.location.homeKind != .existingLocal }
            .map(\.location.codexHome)
        let openCode = OpenCodeAccountsController.shared.accounts.map { OpenCodeSessionSupport.home(for: $0.id) }
        let antigravity = AntigravityAccountsController.shared.accounts.compactMap {
            AntigravityAccountsController.shared.isolatedHome(for: $0.id)
        }
        return (codex + openCode + antigravity).map(\.standardizedFileURL)
    }

    func syncWorkerGitHubAccess(now: Date = Date()) async {
        guard CockpitWorkerEnvironmentSync.isDue(now: now) else { return }
        CockpitWorkerEnvironmentSync.noteRun(at: now)
        let homes = managedWorkerHomes(), shimDirectory = CockpitWorkerEnvironmentSync.shimDirectory
        guard let outcome = await CockpitWorkerToolFiles.sync(homes: homes, shimDirectory: shimDirectory) else {
            return CockpitOrchestrationLog.logger.notice("worker gh access: no gh executable found")
        }
        if outcome.shimWritten || !outcome.updatedFiles.isEmpty {
            let (shim, files) = (outcome.shimWritten, outcome.updatedFiles.count)
            CockpitOrchestrationLog.logger.notice(
                "worker gh access: shim \(shim, privacy: .public), \(files, privacy: .public) startup files updated",
            )
        }
        for failure in outcome.failures {
            CockpitOrchestrationLog.logger.error("worker gh access failed: \(failure, privacy: .public)")
        }
    }
}
