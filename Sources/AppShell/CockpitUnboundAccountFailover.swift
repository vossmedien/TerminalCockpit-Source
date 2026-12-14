import CoreDomain
import Foundation

extension CockpitRootView {
    /// A running CLI binds its native thread before transfer. Never relaunch a threadless writer.
    func moveUnboundSession(_ session: WorkspaceSession, to accountID: AccountID) async {
        guard !CockpitGlobalStopPolicy.shared.isStopped, session.threadID == nil,
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
              let account = accountController.accounts.first(where: { $0.id == accountID }),
              workspaceSessions.first(where: { $0.id == session.id })?.accountID == session.accountID else { return }
        replaceWorkspaceSession(session.movedToAccount(accountID, name: account.alias))
        await persistSessionsAndTiles()
        await assignWorkspaceSessions()
    }
}
