import CockpitInboxFeature
import Foundation
import SessionFeature
import UsageFeature

enum FocusedSessionStatusResolver {
    static func actionableAction(
        for status: SessionTilePresentationStatus,
    ) -> SessionTilePresentationStatus.Action? {
        guard status.action != .reviewTrust else { return nil }
        return status.action
    }

    @MainActor
    static func resolve(
        session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime?,
        reference: ProjectSessionReference?,
        usageState: AccountUsageState?,
    ) -> SessionTilePresentationStatus {
        let terminalAttention = SessionTerminalAttentionSnapshot.current(for: runtime)
        return SessionTilePresentationStatus.resolve(
            activity: runtime?.activity ?? session.activity,
            isProcessRunning: runtime?.lifecycle.isRunning == true,
            isRendererActive: runtime?.attachedOwnerID != nil,
            restoration: session.restoration,
            usageState: usageState,
            lifecycleState: runtime?.lifecycle.state,
            canRestart: runtime?.lifecycle.canRestart == true,
            terminalSnapshot: terminalAttention.text,
            workingDirectory: session.path,
            catalogReference: reference,
            scopeStopped: CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID),
            isRestoring: CockpitRestoreInFlight.showsProgress(for: session.id),
            missingWorktree: CockpitRemovedWorktrees.missing[session.id],
        )
    }
}
