import CodexAPI
import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import TerminalAPI

enum CompanionInstructionPreparation {
    case ready(WorkspaceSession)
    case refused(CompanionCommandResult.Reason, String)
}

extension CockpitRootView {
    func guardedCodexRestore(
        _ session: WorkspaceSession, reviewedPermissions: SessionPermissionConfiguration?, resumes: Bool,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?, permit: CockpitGlobalStopPermit,
        replacementReceipt: WorkspaceSessionReplacementReceipt? = nil,
        existingRetainedOnly: Bool = false,
        authorizeLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
        defersManagedContextRegistration: Bool = false,
    ) async -> WorkspaceRestoreOutcome {
        let permissions = reviewedPermissions
        return await restoreCoordinator.restore(
            session,
            runtime: runtimeStore.materialize(session),
            commands: sessionCommands,
            permissions: permissions,
            force: permissions != nil || resumes,
            stillWanted: stillWanted,
            replacementReceipt: replacementReceipt,
            authorizeLaunch: authorizeLaunch,
            preparations: .init(managed: { candidate in
                try await prepareGuardedManagedRestoreLaunch(
                    candidate, reviewedPermissions: permissions, stillWanted: stillWanted, permit: permit,
                    defersManagedContextRegistration: defersManagedContextRegistration,
                )
            }, retained: { candidate, directory in
                try await guardedRetainedReattachment(
                    candidate, directory: directory, reviewedPermissions: reviewedPermissions,
                    existingRetainedOnly: existingRetainedOnly, stillWanted: stillWanted, permit: permit,
                )
            }, fresh: { candidate, directory in
                try await freshCodexSessionLaunch(
                    candidate, directory: directory, permit: permit, stillWanted: stillWanted,
                    authorizeLaunch: authorizeLaunch,
                )
            }),
        )
    }

    /// This only reattaches an exact, already-running host process. In particular, automatic startup
    /// must try it before loading a potentially huge history. A reviewed policy must go through
    /// managed restoration; an old retained CLI cannot silently keep the permissions it was started with.
    private func guardedRetainedReattachment(
        _ candidate: WorkspaceSession, directory: URL,
        reviewedPermissions: SessionPermissionConfiguration?, existingRetainedOnly: Bool,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?, permit: CockpitGlobalStopPermit,
    ) async throws -> TerminalLaunchConfiguration? {
        // A tile saved without a native thread has no retained process to reattach.
        guard candidate.threadID != nil else { return nil }
        if existingRetainedOnly, isProjectLeadTile(candidate.id) {
            return try await retainedProjectLeadConfiguration(
                candidate, directory: directory, stillWanted: stillWanted, permit: permit,
            )
        }
        guard !isProjectLeadTile(candidate.id), reviewedPermissions == nil,
              !CockpitSessionReopenControl.requiresManagedRemoteRecovery(candidate.id)
        else {
            if existingRetainedOnly {
                throw CancellationError()
            }
            return nil
        }
        let retained = try await CockpitPersistentTerminals.retainedReattachment(
            for: candidate, workingDirectory: directory,
        )
        // Startup may expose only the exact old frontend. Cancellation makes the coordinator skip
        // rather than fall through to a new CLI or App Server.
        if existingRetainedOnly, retained == nil {
            throw CancellationError()
        }
        // Reattaching the proven frontend is independent of its optional observer. terminalConnection
        // can create a backend, so cold retained restoration must leave native observation unknown
        // until an original-bound transport exists.
        return retained?.configuration
    }

    private func prepareGuardedManagedRestoreLaunch(
        _ candidate: WorkspaceSession, reviewedPermissions: SessionPermissionConfiguration?,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?, permit: CockpitGlobalStopPermit,
        defersManagedContextRegistration: Bool = false,
    ) async throws -> CodexSessionLaunch? {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard stillWanted?(candidate) ?? true else { throw CancellationError() }
        guard !requiresImportedSessionReview(candidate) || reviewedPermissions != nil else { return nil }
        let requiresManagedRemoteRecovery = CockpitSessionReopenControl.requiresManagedRemoteRecovery(candidate.id)
        guard !requiresManagedRemoteRecovery || hasOriginalManagedRestoreTask(candidate) else {
            throw NativeControlError(
                "REMOTE_BACKEND_UNAVAILABLE: original managed task binding is unavailable; "
                    + "retained terminal and draft were preserved.",
            )
        }
        let launch = try await managedRestoreLaunch(
            for: candidate, reviewedPermissions: reviewedPermissions,
            defersManagedContextRegistration: defersManagedContextRegistration,
        ) {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard stillWanted?(candidate) ?? true else { throw CancellationError() }
        }
        guard !requiresManagedRemoteRecovery || (launch != nil && hasOriginalManagedRestoreTask(candidate)) else {
            throw NativeControlError(
                "REMOTE_BACKEND_UNAVAILABLE: original managed task binding changed; "
                    + "retained terminal and draft were preserved.",
            )
        }
        return launch
    }

    private func hasOriginalManagedRestoreTask(_ session: WorkspaceSession) -> Bool {
        orchestration?.state.tasks.contains { task in
            !task.isArchived && CockpitSessionReopenControl.matchesAuthoritativeManagedRemoteBinding(
                session, identity: task.responsibleSession,
            )
        } == true
    }

    func bindNativeQuestionIfLoaded(
        for session: WorkspaceSession, threadID: String,
        connection: OrchestrationTerminalConnection, commands: SessionCommandCoordinator,
    ) async throws {
        do {
            try await commands.bindNativeQuestionSession(
                accountID: session.accountID, threadID: threadID, connection: .init(connection),
            )
        } catch CodexNativeQuestionBindingError.threadNotLoaded {
            // A retained terminal can reattach before its optional question observer loads.
            // The remembered original transport lets the watcher bind later.
        }
    }

    /// CompanionBridge durably owns text/command ID before this await. Reuse that same ID for
    /// native input after reopening; no new thread, goal, retry store or focus request is created.
    func prepareCompanionInstructionSession(
        _ expected: WorkspaceSession,
        execution: CockpitCompanionExecution,
    ) async -> CompanionInstructionPreparation {
        guard execution.isCurrent, let permit = CockpitGlobalStopPolicy.shared.workPermit(),
              companionReopenIsCurrent(expected, permit: permit),
              let current = revivedSession(where: { $0.id == expected.id }) else {
            return .refused(.notPermitted, Self.companionReopenNotPermitted)
        }
        do {
            try CockpitAccountWorkReserve.shared.requireWork(current.accountID)
            try execution.require()
            try await reopenCompanionInstructionTile(current, execution: execution)
            try execution.require()
            guard execution.isCurrent, companionReopenIsCurrent(expected, permit: permit, requiresVisibleTile: true)
            else { throw CancellationError() }
            if runtimeStore.runtime(for: current.id)?.lifecycle.isRunning != true {
                guard current.threadID?.isEmpty == false, !requiresImportedSessionReview(current) else {
                    return .refused(.notPermitted, Self.companionReopenNotPermitted)
                }
                try prepareCompanionRestore(current)
                await restore(
                    current.awaitingRestoration(), focusAfterRestore: false, resumes: true,
                    recordsManualOpen: false,
                    stillWanted: { candidate in
                        execution.isCurrent && companionReopenIsCurrent(
                            expected,
                            permit: permit,
                            requiresVisibleTile: true,
                        )
                            && Self.sameCompanionInstructionBinding(expected, candidate)
                    },
                    continuesRestoredWork: false,
                )
            }
            guard execution.isCurrent, companionReopenIsCurrent(expected, permit: permit, requiresVisibleTile: true),
                  let restored = revivedSession(where: { $0.id == expected.id }),
                  runtimeStore.runtime(for: restored.id)?.lifecycle.isRunning == true else {
                return .refused(.failed, companionReopenFailure(expected.id))
            }
            return .ready(restored)
        } catch {
            return .refused(.failed, error.localizedDescription)
        }
    }

    private func reopenCompanionInstructionTile(
        _ session: WorkspaceSession, execution: CockpitCompanionExecution,
    ) async throws {
        try await resumeCompanionResourceSession(session, execution: execution)
        guard !workspaceTiles.isVisible(session.id) else { return }
        workspaceTiles.reopen(session)
        let opened = workspaceTiles.tiles.first { $0.sessionID == session.id }
        guard await persistSessionsAndTiles() else {
            // Only undo this exact presentation change, preserving concurrent user/other-tile work.
            if workspaceTiles.tiles.first(where: { $0.sessionID == session.id }) == opened {
                workspaceTiles.close(session)
            }
            throw SessionCommandUIError.persistenceUnavailable
        }
        CockpitClosedTiles.forget(session.id)
        CockpitWorkerReopenProtection.shared.rememberReopen(
            id: session.id, link: CockpitWorkerLinks.shared.links[session.id],
        )
    }

    private func companionReopenIsCurrent(
        _ expected: WorkspaceSession, permit: CockpitGlobalStopPermit, requiresVisibleTile: Bool = false,
    ) -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitRunningSessionMemory.isTerminating, CockpitCompanion.shared.level >= .steer,
              CockpitGlobalStopPolicy.shared.isCurrent(permit),
              CockpitAccountWorkReserve.shared.blocked[expected.accountID] == nil,
              !requiresVisibleTile || workspaceTiles.isVisible(expected.id),
              let current = revivedSession(where: { $0.id == expected.id }) else { return false }
        return Self.sameCompanionInstructionBinding(expected, current)
    }

    func companionInstructionTargetIsCurrent(_ command: CompanionCommand, session: WorkspaceSession) -> Bool {
        (command.sourceAccountID.map { $0 == session.accountID.rawValue } ?? true)
            && (command.sourceThreadID.map { $0 == session.threadID } ?? true)
    }

    static func sameCompanionInstructionBinding(_ expected: WorkspaceSession, _ current: WorkspaceSession) -> Bool {
        expected.id == current.id && expected.projectID == current.projectID
            && expected.accountID == current.accountID && expected.effectiveHistoryAccountID == current
            .effectiveHistoryAccountID
            && expected.threadID == current.threadID && expected.path == current.path
            && expected.isClaudeSession == current.isClaudeSession && expected.permissions == current.permissions
            && expected.memory == current.memory && expected.computerUsePolicy == current.computerUsePolicy
    }

    static var companionReopenNotPermitted: String {
        String(
            localized: "Die Session kann derzeit nicht sicher vom iPhone geöffnet werden. Bitte am Mac prüfen.",
            bundle: .main,
        )
    }

    static var companionReopenFailed: String {
        String(
            localized: "Die Session konnte nicht wieder geöffnet werden. Deine Nachricht wurde nicht gesendet.",
            bundle: .main,
        )
    }
}

@MainActor
enum CockpitRestoreInFlight {
    /// Inputs of the session facts (`CockpitSessionFactsInputs`).
    static var sessions = Set<SessionID>() {
        didSet { CockpitSessionFactsInputs.changed(oldValue, sessions) }
    }

    private static var retainedOnlySessions = Set<SessionID>() {
        didSet { CockpitSessionFactsInputs.changed(oldValue, retainedOnlySessions) }
    }

    private static var waiters: [SessionID: [CheckedContinuation<Void, Never>]] = [:]

    static func begin(_ sessionID: SessionID, retainedOnly: Bool) -> Bool {
        guard sessions.insert(sessionID).inserted else { return false }
        if retainedOnly {
            retainedOnlySessions.insert(sessionID)
        }
        return true
    }

    /// Probing for an existing frontend is not a start. Keep its current status until reattached.
    static func showsProgress(for sessionID: SessionID) -> Bool {
        sessions.contains(sessionID) && !retainedOnlySessions.contains(sessionID)
    }

    static func wait(for sessionID: SessionID) async {
        guard sessions.contains(sessionID) else { return }
        await withCheckedContinuation { waiters[sessionID, default: []].append($0) }
    }

    static func finish(_ sessionID: SessionID) {
        sessions.remove(sessionID)
        retainedOnlySessions.remove(sessionID)
        let waiting = waiters.removeValue(forKey: sessionID) ?? []
        waiting.forEach { $0.resume() }
    }
}
