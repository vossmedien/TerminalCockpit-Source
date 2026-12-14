import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import TerminalSwiftTermAdapter

/// The original restore owns runtime/Goal state; this consumer owns only its durable intent.
@MainActor
enum CockpitSessionReopenControl {
    static var inFlight = Set<String>()
    /// A later close cancels this exact request, even if the tile is opened again.
    static var openingTargets = [SessionID: String]()
    /// The exact failed remote generation must never fall back to a local restore.
    static var managedRemoteRecoveryTargets = [SessionID: String]()
    /// Launch receipts read from SQL for in-flight requests, keyed by request ID.
    static var launchReceipts = [String: NativeInstructionReceipt]()

    static func requiresManagedRemoteRecovery(_ sessionID: SessionID) -> Bool {
        guard let requestID = managedRemoteRecoveryTargets[sessionID] else { return false }
        return openingTargets[sessionID] == requestID
    }

    static func matches(_ request: SessionReopenRequest, _ session: WorkspaceSession) -> Bool {
        session.id.rawValue.uuidString.lowercased() == request.sessionID
            && session.accountID.rawValue.uuidString.lowercased() == request.accountID
            && session.threadID == request.expectedThreadID && session.path == request.expectedWorkingDirectory
    }

    static func mayRollback(_ changed: WorkspaceSession, current: WorkspaceSession, running: Bool) -> Bool {
        !running && sameBinding(changed, current) && changed.project == current.project
            && changed.session == current.session && changed.account == current.account
            && changed.instructions == current.instructions && changed.transcript.map(\.id) == current.transcript
            .map(\.id)
            && changed.updatedAt == current.updatedAt && changed.restoration == current.restoration
            && changed.handoffOrigin == current.handoffOrigin
    }
}

extension CockpitRootView {
    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runSessionReopenControlCycle() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace else { return true }
        let plain = await runSessionReopenControlCycle(inbox: SessionReopenInbox(inbox: .standard, resumesGoal: false))
        let goals = await runSessionReopenControlCycle(inbox: SessionReopenInbox(inbox: .standard, resumesGoal: true))
        return plain || goals
    }

    /// Under the launch hold a request stays queued (and an interrupted `opening` unsettled).
    @discardableResult
    func runSessionReopenControlCycle(inbox: SessionReopenInbox) async -> Bool {
        guard !recoveryDecisionGate.holdsAutomaticWork else { return true }
        do {
            let receipts = try await Task.detached(priority: .utility) { try inbox.receipts() }.value
            for receipt in receipts {
                guard !CockpitSessionReopenControl.inFlight.contains(receipt.request.id) else { continue }
                if receipt.phase == .opening {
                    _ = try await Task.detached(priority: .utility) {
                        try inbox.transition(
                            id: receipt.request.id, expected: .opening, to: .unknown,
                            detail: "Restore interrupted; inspect binding, never replay.",
                        )
                    }.value
                } else if receipt.phase == .queued {
                    await executeSessionReopen(receipt.request, inbox: inbox)
                }
            }
            return receipts.contains { [.queued, .opening].contains($0.phase) }
        } catch {
            CockpitOrchestrationLog.logger.error("session-reopen receipt read/write failed")
            return true
        }
    }

    private func executeSessionReopen(_ request: SessionReopenRequest, inbox: SessionReopenInbox) async {
        guard CockpitSessionReopenControl.inFlight.insert(request.id).inserted else { return }
        defer { CockpitSessionReopenControl.inFlight.remove(request.id) }
        await loadSessionReopenLaunch(request)
        defer { CockpitSessionReopenControl.launchReceipts.removeValue(forKey: request.id) }
        do {
            _ = try CockpitControlGate.admit(request) // First; `authorizeSessionReopen` asks before each effect.
            try await loadBulkGoalResumeAuthorization(request)
            defer { CockpitBulkGoalResumeControl.authorizations.removeValue(forKey: request.id) }
            guard let session = revivedSession(where: { CockpitSessionReopenControl.matches(request, $0) })
            else { throw NativeControlError("TARGET_CHANGED: account/session/thread/CWD mismatch.") }
            try await CockpitTypingLock.tryRunForExplicitRestore(session.id, project: session.projectID) {
                let session = try await releasingHeldRuntimeSwitch(session, request: request)
                let woke = try await wakeSleepingSessionForReopen(session, request: request, inbox: inbox)
                guard !woke else { return }
                try await executeLockedSessionReopen(session, request: request, inbox: inbox)
            }
        } catch {
            await recordSessionReopenFailure(error, request: request, inbox: inbox)
        }
    }

    private func executeLockedSessionReopen(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws {
        try requireSessionReopen(session, request: request, opening: false)
        let requiresManagedRemoteRecovery = runtimeStore.runtime(for: session.id).map {
            CockpitSessionReopenControl.replaceableRecoveryRemote(session, runtime: $0)
        } == true
        if request.resumeGoalCreatedAt != nil {
            try await executeSessionGoalResume(session, request: request, inbox: inbox)
            return
        }
        if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
            guard request.repairDirectory == nil else {
                throw NativeControlError("ACTIVE_RUNTIME: directory repair refused.")
            }
            if let runtime = runtimeStore.runtime(for: session.id),
               !CockpitSessionReopenControl.replaceableRecoveryProcess(session, runtime: runtime) {
                try await confirmRunningSessionReopen(session, runtime: runtime, request: request, inbox: inbox)
                return
            }
        }
        guard !CockpitRestoreInFlight.sessions.contains(session.id) else {
            throw NativeControlError("RESTORE_BUSY: another restore owns this target.")
        }
        CockpitSessionReopenControl.openingTargets[session.id] = request.id
        defer {
            CockpitSessionReopenControl.openingTargets.removeValue(forKey: session.id)
            CockpitSessionReopenControl.managedRemoteRecoveryTargets.removeValue(forKey: session.id)
        }
        if requiresManagedRemoteRecovery {
            CockpitSessionReopenControl.managedRemoteRecoveryTargets[session.id] = request.id
        }
        let target = try await prepareSessionReopenTarget(session, request: request, inbox: inbox)
        let interruptedGoal = await interruptedClaudeGoal(target)
        // Finish the original restore before visibility can trigger automatic recovery.
        try await restoreSessionReopen(target, request: request)
        try requireCompletedSessionReopenRestore(target)
        _ = try runningSessionReopen(target)
        try authorizeSessionReopen(request, target: target)
        try await openTileForSessionReopen(target, requestID: request.id)
        try await confirmSessionReopen(target, request: request, inbox: inbox, expected: .opening, phase: .opened)
        continueReopenedClaudeGoal(target, goal: interruptedGoal)
    }

    /// An explicit wake: a sleeping original resumes through the stage 3 path (same thread, Goal and
    /// account), which the ordinary restore refuses for a sleep record.
    private func wakeSleepingSessionForReopen(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws -> Bool {
        guard request.repairDirectory == nil, request.resumeGoalCreatedAt == nil,
              Self.wakesForInput(
                  CockpitResourceComposition.shared.sleeps[session.id],
                  running: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              ) else { return false }
        try requireSessionReopen(session, request: request, opening: false)
        CockpitSessionReopenControl.openingTargets[session.id] = request.id
        defer { CockpitSessionReopenControl.openingTargets.removeValue(forKey: session.id) }
        try await resumeResourceSession(
            session, focusAfterRestore: false, holdingTypingLock: true,
            authorize: { try authorizeSessionReopen(request, target: session) },
        )
        guard let current = revivedSession(where: { $0.id == session.id }),
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else {
            throw NativeControlError("RESTORE_INCOMPLETE: the sleeping original did not resume.")
        }
        try await openTileForSessionReopen(current, requestID: request.id)
        try await confirmRunningSessionReopen(current, runtime: runtime, request: request, inbox: inbox)
        return true
    }

    private func confirmRunningSessionReopen(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws {
        let arguments = runtime.lifecycle.processIdentifier
            .flatMap(RetainedTerminalProcessInspection.arguments(of:))
        if arguments?.contains("--remote") == true {
            try await presentRunningRemoteSession(session, runtime: runtime, request: request, inbox: inbox)
            return
        }
        guard CockpitSessionReopenControl.mayConfirmRunningNoOp(arguments: arguments) else {
            throw NativeControlError(
                "REMOTE_UNCONFIRMED: original frontend retained; backend and editable draft "
                    + "cannot be confirmed safe for replacement.",
            )
        }
        try releaseSessionLatchForReopen(session, request: request, runtime: runtime)
        try await confirmSessionReopen(session, request: request, inbox: inbox, expected: .queued, phase: .noOp)
    }

    private func recordSessionReopenFailure(
        _ error: Error, request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async {
        if request.ownerHandback != nil, let reason = Self.ownerHandbackWaitReason(error) {
            await Task.detached(priority: .utility) {
                try? inbox.deferOwnerHandback(id: request.id, reason: reason)
            }.value
            return
        }
        let detail = Self.sessionReopenFailure(error)
        await Task.detached(priority: .utility) {
            guard let receipt = try? inbox.status(id: request.id), [.queued, .opening].contains(receipt.phase)
            else { return }
            _ = try? inbox.transition(
                id: request.id, expected: receipt.phase, to: receipt.phase == .queued ? .refused : .unknown,
                detail: detail,
            )
        }.value
    }

    private static func sessionReopenFailure(_ error: Error) -> String {
        if error is CockpitGlobalStopPolicyError {
            return "GLOBAL_STOP: current permit refused."
        }
        if error is CockpitScopeStopError {
            return "SCOPE_STOP: project/session latch retained."
        }
        if error is CockpitTypingBusy {
            return "CONTROL_BUSY: another action owns the session."
        }
        return String(error.localizedDescription.prefix(2000))
    }

    private func prepareSessionReopenTarget(
        _ session: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws -> WorkspaceSession {
        if let directory = request.repairDirectory {
            return try await repairSessionWorkingDirectory(session, directory: directory) {
                try requireSessionReopen(session, request: request)
                _ = try await Task.detached(priority: .utility) {
                    try inbox.transition(id: request.id, expected: .queued, to: .opening)
                }.value
                try requireSessionReopen(session, request: request)
            }
        }
        _ = try await Task.detached(priority: .utility) {
            try inbox.transition(id: request.id, expected: .queued, to: .opening)
        }.value
        try requireSessionReopen(session, request: request)
        return session
    }

    func requireSessionReopen(
        _ expected: WorkspaceSession, request: SessionReopenRequest, opening: Bool = true,
    ) throws {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitRunningSessionMemory.isTerminating,
              !opening || CockpitSessionReopenControl.openingTargets[expected.id] == request.id,
              let current = revivedSession(where: { $0.id == expected.id }),
              CockpitSessionReopenControl.sameBinding(
                  expected, current, restrictedLead: isProjectLeadTile(expected.id) && !expected.isClaudeSession,
              ), current.threadID?.isEmpty == false,
              !requiresImportedSessionReview(current) else {
            throw NativeControlError("TARGET_CHANGED: original restore binding unavailable.")
        }
        try requireBulkGoalResumeAuthorization(request)
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitScopeStopLatch.shared.requireAllowed(
            session: request.releaseSessionLatch ? nil : current.id,
            project: current.projectID,
        )
        try CockpitAccountWorkReserve.shared.requireWork(current.accountID)
        try authorizeSessionReopen(request, target: current)
        // Opening the runtime never resumes a paused Goal; only an interrupted open Claude goal goes on once.
    }

    func releaseSessionLatchForReopen(
        _ session: WorkspaceSession, request: SessionReopenRequest, runtime: WorkspaceSessionRuntime,
    ) throws {
        guard request.releaseSessionLatch else { return }
        do { try CockpitScopeStopLatch.shared.releaseSession(session.id, project: session.projectID) }
        catch { runtime.updateDescriptor(session); throw error }
    }

    func confirmSessionReopen(
        _ expectedSession: WorkspaceSession, request: SessionReopenRequest, inbox: SessionReopenInbox,
        expected: SessionReopenPhase, phase: SessionReopenPhase,
    ) async throws {
        try authorizeSessionReopen(request, target: expectedSession)
        guard phase == .noOp || (workspaceTiles.isVisible(expectedSession.id)
            && CockpitSessionReopenControl.openingTargets[expectedSession.id] == request.id) else {
            throw CancellationError()
        }
        let (pid, birth) = try runningSessionReopen(expectedSession)
        _ = try await Task.detached(priority: .utility) {
            try inbox.transition(
                id: request.id, expected: expected, to: phase,
                runtimeIdentifier: "\(pid)-\(birth.timeIntervalSince1970)", processID: pid,
                processStartedAt: birth, workingDirectory: expectedSession.path,
                detail: "Original runtime confirmed; only an interrupted open Claude goal continues once.",
            )
        }.value
    }
}
