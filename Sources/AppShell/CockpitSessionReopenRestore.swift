import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func restoreSessionReopen(_ session: WorkspaceSession, request: SessionReopenRequest) async throws {
        try requireSessionReopen(session, request: request)
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let pending = session.awaitingRestoration()
        guard let runtime = runtimeStore.materialize(pending),
              CockpitSessionReopenControl.mayRestore(session, runtime: runtime) else {
            throw NativeControlError("ACTIVE_RUNTIME: target changed before restore.")
        }
        try releaseSessionLatchForReopen(session, request: request, runtime: runtime)
        replaceWorkspaceSession(pending)
        let inputGeneration = runtime.lifecycle.userInputGeneration
        let wasRunning = runtime.lifecycle.isRunning
        let previousPID = runtime.lifecycle.processIdentifier
        let previousBirth = previousPID.flatMap(ProcessAncestry.startDate)
        let replacementReceipt = WorkspaceSessionReplacementReceipt()
        await restore(
            pending, focusAfterRestore: false, resumes: true, recordsManualOpen: false,
            stillWanted: { candidate in
                guard CockpitGlobalStopPolicy.shared.isCurrent(permit),
                      CockpitSessionReopenControl.openingTargets[session.id] == request.id,
                      !scopeStopped(candidate),
                      CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
                      runtimeStore.runtime(for: session.id) === runtime,
                      runtime.lifecycle.userInputGeneration == inputGeneration,
                      let current = revivedSession(where: { $0.id == session.id }),
                      CockpitSessionReopenControl.sameBinding(
                          session, current, restrictedLead: isProjectLeadTile(session.id) && !session.isClaudeSession,
                      ),
                      CockpitSessionReopenControl.sameBinding(
                          session, candidate, restrictedLead: isProjectLeadTile(session.id) && !session.isClaudeSession,
                      ),
                      (try? authorizeSessionReopen(request, target: current)) != nil else { return false }
                return CockpitSessionReopenControl.recoveryProcessIsCurrent(
                    session, runtime: runtime, wasRunning: wasRunning, previousPID: previousPID,
                    previousBirth: previousBirth, receipt: replacementReceipt,
                )
            },
            continuesRestoredWork: false,
            replacementReceipt: replacementReceipt,
        )
    }

    /// A held switch is released before anything of the reopen happens, the STOP latch included; a rollback
    /// that moved the tile back to its source ends this request, which named the switched binding.
    func releasingHeldRuntimeSwitch(
        _ session: WorkspaceSession, request: SessionReopenRequest,
    ) async throws -> WorkspaceSession {
        try await releaseHeldRuntimeSwitch(of: session.id)
        guard let current = revivedSession(where: { CockpitSessionReopenControl.matches(request, $0) }) else {
            throw NativeControlError(
                "SWITCH_ROLLED_BACK: a held runtime switch was rolled back; the tile is on its source binding again.",
            )
        }
        return current
    }

    /// A restore that returned without starting names why, instead of a bare `RESTORE_INCOMPLETE`.
    func requireCompletedSessionReopenRestore(_ target: WorkspaceSession) throws {
        if let failure = revivedSession(where: { $0.id == target.id })?.restorationFailure {
            throw NativeControlError("RESTORE_FAILED: " + failure.message)
        }
        guard let restored = revivedSession(where: { $0.id == target.id }),
              restored.restoration == .none,
              runtimeStore.runtime(for: target.id)?.requiresRestore == false else {
            throw NativeControlError(sessionReopenRestoreRefusal(target))
        }
    }

    private func sessionReopenRestoreRefusal(_ target: WorkspaceSession) -> String {
        if CockpitRuntimeSwitchTransactions.held.contains(target.id) {
            return CockpitRuntimeSwitchTransactions.heldDetail(nil)
        }
        if scopeStopped(target) {
            return "SCOPE_STOP: project/session latch retained."
        }
        if CockpitClaudeMigration.inFlight.contains(target.id) {
            return "MIGRATION_RUNNING: the tile is being migrated."
        }
        if CockpitAccountWorkReserve.shared.blocked[target.accountID] != nil {
            return "ACCOUNT_RESERVE: the account's work reserve holds new work."
        }
        return "RESTORE_INCOMPLETE: original restoration was not confirmed."
    }
}
