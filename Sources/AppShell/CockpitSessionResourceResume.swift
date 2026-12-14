import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature

extension CockpitRootView {
    func requestResourceResume(_ session: WorkspaceSession) {
        if requiresImportedSessionReview(session) {
            pendingImportedSessionRestore = session
            return
        }
        Task {
            do { try await resumeResourceSession(session) }
            catch { showSessionErrorMessage(String(
                localized: "Wiederaufnahme ungeklärt. Originalzustand prüfen.",
                bundle: .main,
            )) }
        }
    }

    func redirectResourceFocus(_ session: WorkspaceSession, manual: Bool) -> Bool {
        guard CockpitResourceComposition.shared.blocksPassiveRestore(session.id) else { return false }
        if manual {
            requestResourceResume(session)
        }
        return true
    }

    func permitsResourceRestore(
        _ session: WorkspaceSession, reviewedPermissions: SessionPermissionConfiguration?, manual: Bool,
    ) async -> Bool {
        guard !CockpitResourceComposition.shared.permitsMaterialization(session.id) else { return true }
        if manual, let reviewedPermissions {
            do { try await resumeResourceSession(session, reviewedPermissions: reviewedPermissions) }
            catch { showSessionError(error) }
        }
        return false
    }

    func resumeResourceStoppedSession(
        _ session: WorkspaceSession, reviewedPermissions: SessionPermissionConfiguration?,
    ) async throws -> Bool {
        guard CockpitResourceComposition.shared.blocksPassiveRestore(session.id) else { return false }
        guard CockpitResourceComposition.shared.sleeps[session.id]?.isResumable == true else {
            throw CockpitResourceControlError.sleepProtected
        }
        // Only the existing explicit Stop/Fortsetzen entry owns this release, never automatic sleep.
        try CockpitScopeStopLatch.shared.releaseSession(session.id, project: session.projectID)
        try await resumeResourceSession(
            session, reviewedPermissions: reviewedPermissions, focusAfterRestore: false, holdingTypingLock: true,
        )
        return true
    }

    func resumeCompanionResourceSession(
        _ session: WorkspaceSession,
        execution: CockpitCompanionExecution,
    ) async throws {
        if CockpitResourceComposition.shared.blocksPassiveRestore(session.id) {
            try await resumeResourceSession(session, focusAfterRestore: false, authorize: { try execution.require() })
            try execution.require()
        }
    }

    /// A user/Companion action restores exactly one durable original. It sends no input or Goal command.
    func resumeResourceSession(
        _ session: WorkspaceSession, reviewedPermissions: SessionPermissionConfiguration? = nil,
        focusAfterRestore: Bool = true,
        holdingTypingLock: Bool = false,
        authorize: @escaping @MainActor @Sendable () async throws -> Void = {},
    ) async throws {
        let resources = CockpitResourceComposition.shared
        // A stranded sleep resumes the same way; its original CLI has already ended.
        guard isPrimaryWindow, let sleeping = resources.sleeps[session.id], sleeping.isResumable,
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
              let reference = session.persistedReference,
              sleeping.anchor.matches(reference, provider: session.isClaudeSession ? "claude" : "codex"),
              reviewedPermissions == nil || reviewedPermissions == reference.permissions,
              !requiresImportedSessionReview(session) || reviewedPermissions != nil else {
            throw CockpitResourceControlError.sleepProtected
        }
        let resume: @MainActor () async throws -> Void = {
            let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            // A woken Claude lead gets its project state from the receipts, not by rereading.
            await writeLeadWakeContext(session)
            let receipt = WorkspaceSessionReplacementReceipt()
            let validate = resourceResumeValidation(session, sleeping: sleeping, permit: permit, authorize: authorize)
            try await resources.withExplicitResume(sleeping) {
                try await resources.withManualStart(session.id) {
                    _ = try await SessionSleepTransaction.resume(
                        sleeping, persist: resources.persistSleep, validate: validate, resumeOriginal: { validation in
                            try await restoreResourceOriginal(
                                session, sleeping: sleeping, permissions: reviewedPermissions ?? session.permissions,
                                receipt: receipt, permit: permit, validate: validation,
                            )
                        }, verifyOriginal: {
                            try await verifyResourceResume(session, sleeping: sleeping, receipt: receipt)
                        },
                    )
                }
            }
            resources.noteUse(session.id)
            if focusAfterRestore, let restored = workspaceSessions.first(where: { $0.id == session.id }) {
                focusRunning(restored)
            }
        }
        if holdingTypingLock {
            guard CockpitTypingLock.isHeld(session.id) else { throw CockpitTypingBusy() }
            try await resume()
        } else {
            try await CockpitTypingLock.tryRun(session.id, resume)
        }
    }

    private func restoreResourceOriginal(
        _ session: WorkspaceSession, sleeping: SessionSleepRecord, permissions: SessionPermissionConfiguration,
        receipt: WorkspaceSessionReplacementReceipt, permit: CockpitGlobalStopPermit,
        validate: SessionSleepTransaction.Validation,
    ) async throws {
        try await validate()
        let pending = session.awaitingRestoration()
        replaceWorkspaceSession(pending)
        await restore(
            pending, focusAfterRestore: false,
            reviewedPermissions: permissions, resumes: true,
            recordsManualOpen: false,
            stillWanted: { candidate in
                candidate.persistedReference.map {
                    sleeping.anchor.matches($0, provider: sleeping.anchor.provider)
                } == true && !scopeStopped(candidate) && CockpitGlobalStopPolicy.shared
                    .isCurrent(permit)
            }, continuesRestoredWork: false, replacementReceipt: receipt,
        )
        try await validate()
    }

    private func resourceResumeValidation(
        _ session: WorkspaceSession, sleeping: SessionSleepRecord, permit: CockpitGlobalStopPermit,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) -> SessionSleepTransaction.Validation {
        { @MainActor in
            try await authorize()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
            try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
            guard !CockpitRunningSessionMemory.isTerminating,
                  workspaceSessions.contains(where: {
                      $0.persistedReference
                          .map { sleeping.anchor.matches($0, provider: sleeping.anchor.provider) } == true
                  }), ClaudeUnsentMessages.pending[session.id] == nil,
                  !CockpitChatDraftStore
                  .hasDraft(session: session.id, account: session.accountID)
            else { throw CockpitResourceControlError.bindingChanged }
        }
    }

    private func verifyResourceResume(
        _ session: WorkspaceSession, sleeping: SessionSleepRecord, receipt: WorkspaceSessionReplacementReceipt,
    ) async throws {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let pid = runtime.lifecycle.processIdentifier, let birth = ProcessAncestry.startDate(of: pid),
              receipt.confirmsOwnedLaunch(pid: pid, birth: birth)
        else { throw CockpitResourceControlError.startUnconfirmed }
        if session.isClaudeSession {
            try await verifyClaudeResourceResume(session, sleeping: sleeping)
            return
        }
        guard let commands = sessionCommands, let thread = session.threadID,
              let context = orchestration?.currentContext(forSession: session.id),
              context.identity.accountID == session.accountID, context.identity.threadID == thread,
              let lease = try await commands.nativeWorkReadLease(
                  accountID: session.accountID,
                  threadID: thread,
                  sessionID: session.id,
              ),
              CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: context.identity)
        else { throw CockpitResourceControlError.bindingChanged }
        let observation = try await commands.observeCLI(
            accountID: session.accountID,
            threadID: thread,
            nativeWorkLease: lease,
        )
        try await lease.validateBinding()
        guard observation.goal.map(SessionSleepAnchor.Goal.init) == sleeping.anchor.goal,
              observation.waiting?.endedTurnID == sleeping.anchor.completedTurnID,
              observation.nativeWork?.hasEndedWork(ignoringWaitLoops: isBoundProjectLead(session)) == true,
              !observation.isWorking,
              runtime.lifecycle.processIdentifier == pid, ProcessAncestry.startDate(of: pid) == birth else {
            throw CockpitResourceControlError.bindingChanged
        }
    }
}
