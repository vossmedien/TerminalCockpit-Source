import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func applyThreadTransferOutcome(
        _ outcome: SessionThreadTransferOutcome, to current: WorkspaceSession,
        modelSelection: SessionModelSelection?, restoreAfterTransfer: Bool, permit: CockpitGlobalStopPermit,
        transition: CockpitAccountSwitchTransition?,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> WorkspaceSession {
        try authorize()
        try requireThreadTransferSource(current, permit: permit)
        guard outcome.threadID == current.threadID else {
            throw SessionAccountTransferError(.nativeTransfer, "Originalthread der Übertragung unbestätigt.")
        }
        windowRegistry.release(current.id, for: currentWindowID)
        var moved = current.movedToAccount(
            outcome.account.id, name: outcome.account.name, provider: current.provider,
        )
        if let modelSelection {
            moved = moved.withConfiguredModel(modelSelection.model, reasoning: modelSelection.reasoningEffort)
        }
        try transition?.recordTarget(moved, replacing: current)
        replaceWorkspaceSession(moved)
        guard await persistSessionsAndTiles() else {
            throw SessionAccountTransferError(.targetPersistence, "Gespeicherte Zielbindung unbestätigt.")
        }
        try authorize()
        try await rebindAccountTransferredProjectLead(from: current, to: moved)
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try await restoreAfterAccountTransfer(
            moved, enabled: restoreAfterTransfer, permit: permit, transition: transition, authorize: authorize,
        )
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        await assignWorkspaceSessions()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        // Native rebinding keeps history; reference(for:) authenticates its cached entry as the moved account.
        if outcome.threadID != current.threadID || outcome.historyAccountID != current.effectiveHistoryAccountID {
            await refreshSessionCatalog()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        }
        rememberNativeControlSelection(moved)
        return moved
    }

    private func restoreAfterAccountTransfer(
        _ session: WorkspaceSession, enabled: Bool, permit: CockpitGlobalStopPermit,
        transition: CockpitAccountSwitchTransition?,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        guard enabled else { return }
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try authorize()
        await restore(
            session, focusAfterRestore: false, reviewedPermissions: session.permissions,
            stillWanted: { _ in (try? authorize()) != nil },
            replacementReceipt: transition?.replacement,
        )
        try authorize()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        let currentSession = windowRegistry.hotSession(for: session.id)
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              currentSession?.accountID == session.accountID,
              currentSession?.hasRestorationFailure == false
        else {
            let failure = currentSession?.restorationFailure?.message
            throw SessionAccountTransferError(
                .targetRestore, "Die Zielbindung ist gespeichert; der Zielstart ist nicht bestätigt. "
                    + (failure ?? "Die ursprüngliche Session prüfen; kein automatischer Rückstart."),
            )
        }
    }
}

extension WorkspaceSession {
    func pendingRestore() -> WorkspaceSession {
        movedToAccount(accountID, name: account, provider: provider)
    }

    func movedToAccount(
        _ accountID: AccountID,
        name: String,
        startsImmediately: Bool = true,
        provider: RuntimeProviderID? = nil,
    ) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: threadID, projectID: projectID, accountID: accountID,
            historyAccountID: threadID == nil ? nil : effectiveHistoryAccountID,
            project: project, session: session, account: name, model: model, reasoning: reasoning,
            permissions: permissions, memory: memory, computerUsePolicy: computerUsePolicy, path: path,
            activity: startsImmediately ? .starting : activity, instructions: instructions,
            transcript: startsImmediately ? [] : transcript,
            updatedAt: Date(),
            restoration: startsImmediately ? .pending : restoration, handoffOrigin: handoffOrigin,
            provider: provider ?? (accountID == self.accountID ? self.provider : nil),
        )
    }
}
