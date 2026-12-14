import CoreDomain
import Foundation
import SessionFeature

/// A new Claude API conversation needs the user's own choice with billing confirmation, or the one-time
/// grant of a limit switch (user decisions 27.10.2026). Both are settled in prepare while the source still
/// runs: the confirmation never waits behind a stopped source, and a refusal leaves the source as it was.
extension CockpitRootView {
    func admitRuntimeSwitchAPIStart(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws {
        let target = transaction.intent.target
        guard transaction.intent.activatesTarget, target.provider == .claude,
              let account = ClaudeAccountsController.shared.account(target.accountID), account.isAPI,
              try await runtimeSwitchExistingThread(transaction.intent, source: adapter.source).thread == nil
        else { return }
        if let token = ClaudeAPISessionSupport.authorizedStart, token.account == account.id, !token.used {
            return
        }
        guard CockpitResourceComposition.shared.manualStarts.contains(adapter.source.id) else {
            throw NativeControlError(
                "Claude-API-Konten starten nur, wenn du sie selbst wählst; Quelle bleibt unverändert.",
            )
        }
        // A switch requested through the inbox (helper, bulk) has no one to click a modal dialog:
        // it used to block the main thread forever (31.10.2026, leads to an API account). Only the
        // window's own choice may confirm the billing start.
        guard CockpitRuntimeSwitchTransactions.requestID == nil else {
            throw NativeControlError(
                "Claude-API-Konten nur im Fenster bestätigen; der Auftrag bleibt unverändert.",
            )
        }
        guard ClaudeAPISession.confirm(
            account: account, model: target.model, directory: URL(fileURLWithPath: adapter.source.path),
            workspaceID: account.workspaceID,
        ) else {
            throw NativeControlError("Start auf dem Claude-API-Konto nicht bestätigt; Quelle bleibt unverändert.")
        }
        adapter.confirmedAPIStart = account.id
    }

    /// Runs the configuration of the target's new conversation under the grant settled in prepare, so the
    /// user is not asked a second time after the source stopped. A resume keeps its binding and needs none.
    func withRuntimeSwitchAPIStart<T>(
        _ target: WorkspaceSession, adapter: CockpitRuntimeSwitchAdapter?, isNew: Bool,
        _ start: () async throws -> T,
    ) async throws -> T {
        guard isNew else { return try await start() }
        guard adapter?.confirmedAPIStart == target.accountID else {
            return try await ClaudeAPISessionSupport.startingAuthorized(
                tile: target.id, account: target.accountID, start,
            )
        }
        let resources = CockpitResourceComposition.shared
        let manual = resources.manualStarts.remove(target.id) != nil
        ClaudeAPISessionSupport.grantStart(tile: target.id, account: target.accountID)
        defer {
            ClaudeAPISessionSupport.revokeStart(tile: target.id, account: target.accountID)
            if manual {
                resources.manualStarts.insert(target.id)
            }
        }
        return try await start()
    }
}
