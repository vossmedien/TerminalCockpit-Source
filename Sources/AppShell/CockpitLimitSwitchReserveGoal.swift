import CockpitInboxFeature
import CodexAPI
import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionFeature

struct ReservePausedGoal {
    let source: WorkspaceSession
    let goal: CodexThreadGoalSnapshot
    let quotaPause: OrchestrationDecision?

    static func proof(_ goal: CodexThreadGoalSnapshot) -> OrchestrationQuotaPauseProof? {
        guard let createdAt = goal.createdAt, createdAt > 0 else { return nil }
        return .init(
            createdAt: createdAt,
            objectiveSHA256: SHA256.hash(data: Data(goal.objective.utf8)).map { String(format: "%02x", $0) }.joined(),
            tokenBudget: goal.tokenBudget,
        )
    }

    /// The exact native resume picker owns its single Return; it consumes no queued information.
    /// Different bindings, work inputs and uncertain sends still hold automatic recovery.
    static func permitsPendingInputs(
        _ inputs: [CockpitQueuedInput], records: [String: NativeInstructionRecord], target: NativeInstructionTarget,
    ) -> Bool {
        func waitingPeer(_ record: NativeInstructionRecord) -> Bool {
            record.receipt.phase == .waiting && record.receipt.target == target
                && record.receipt.sendingAt == nil && record.receipt.nativeTurnID == nil
                && record.receipt.launchPlan == nil && record.receipt.authorizationID?.isEmpty == false
                && ["session-note", "external-note"].contains(record.receipt.authorizationScope ?? "")
        }
        guard target.runtimeRevision != nil, inputs.allSatisfy({ input in
            guard input.sender == .peer, !input.legacyDeliveryUncertain,
                  let record = input.nativeIntentID.flatMap({ records[$0] }), record.text == input.text
            else { return false }
            return waitingPeer(record)
        }) else { return false }
        return records.values.filter {
            $0.receipt.target.sessionID == target.sessionID
                && [.waiting, .sending, .submitted, .unknown].contains($0.receipt.phase)
        }.allSatisfy(waitingPeer)
    }
}

extension CockpitRootView {
    /// The goal reserve protection paused on this tile, read before the switch so the destination
    /// resumes exactly that goal; the transfer itself only resumes goals that were active.
    func reservePausedGoal(_ session: WorkspaceSession) async -> ReservePausedGoal? {
        guard !session.isClaudeSession, !scopeStopped(session), !userPausedGoal(session),
              let thread = session.threadID, let sessionCommands,
              let runtime = runtimeStore.runtime(for: session.id),
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration else { return nil }
        let binding = RuntimeSwitchSourceBinding(session)
        let controller = orchestration
        let context = controller?.currentContext(forSession: session.id)
        guard let permit = try? CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: session.id, project: session.projectID,
        ), let backend = context?.identity,
        let lease = try? await sessionCommands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: backend),
        let native = try? await lease.snapshot(), native.goalWasRead, let goal = native.goal,
        goal.state == .paused, let proof = ReservePausedGoal.proof(goal),
        !Task.isCancelled, CockpitGlobalStopPolicy.shared.isCurrent(permit),
        !scopeStopped(session), !userPausedGoal(session),
        workspaceSessions.contains(where: { RuntimeSwitchSourceBinding($0) == binding }),
        runtimeStore.runtime(for: session.id) === runtime,
        runtime.lifecycle.existingProcessIdentity == process,
        runtime.lifecycle.userInputGeneration == input, self.sessionCommands === sessionCommands,
        orchestration === controller,
        controller?.currentContext(forSession: session.id)?.identity == context?.identity else { return nil }
        let pause = context.flatMap {
            OrchestrationCurrentSession.matches($0.identity, session) && $0.workingDirectory.path == session.path
                ? controller?.confirmedQuotaPause(for: $0.identity, goal: proof) : nil
        }
        // A terminal /goal pause need not create a Cockpit manual-pause receipt. Any user input
        // after this action began invalidates its automatic provenance, including before capture.
        if let pause, input != 0,
           runtime.lifecycle.lastUserKeystroke.map({ $0 > pause.createdAt }) ?? true {
            return nil
        }
        // The older local marker has no input timestamp. With any user input its provenance is
        // insufficient; only the exact journal proof can establish the later automatic pause.
        let ownPause = input == 0 && CockpitAccountWorkReserve.shared.pausedAtReserve.contains(session.id)
        guard ownPause || pause != nil else { return nil }
        return .init(source: session, goal: goal, quotaPause: pause)
    }

    /// A native goal stopped at the limit keeps `usageLimited` on the new account and nothing resumed
    /// it (19.10.2026: a projectx goal stayed limited for hours after its switch). It continues only
    /// through the durable, exactly bound resume port; its consumer checks the new account's quota,
    /// reserve, manual pause and STOP again. A tile that is not running keeps its goal until opened.
    /// False only when the port refused the request.
    func resumeUsageLimitedGoal(_ id: SessionID) async -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == id }), !session.isClaudeSession,
              runtimeStore.runtime(for: id)?.lifecycle.isRunning == true, !userPausedGoal(session),
              !isGoalFreeRole(id), let thread = session.threadID, let commands = sessionCommands,
              let goal = try? await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
              goal.state == .usageLimited, let createdAt = goal.createdAt else { return true }
        do {
            let request = try SessionReopenRequest(
                id: UUID().uuidString, sessionID: id.rawValue.uuidString,
                accountID: session.accountID.rawValue.uuidString,
                expectedThreadID: thread, expectedWorkingDirectory: session.path, origin: .app,
            ).resumingGoal(
                createdAt: createdAt,
                objectiveSHA256: SHA256.hash(data: Data(goal.objective.utf8)).map { String(format: "%02x", $0) }
                    .joined(),
            )
            _ = try await queuedGoalResumeControlReceipt(session, request: request)
            CockpitOrchestrationLog.logger.notice("limit switch goal resume queued \(request.id, privacy: .public)")
            return true
        } catch {
            CockpitOrchestrationLog.logger.error("limit switch goal resume refused: \(error.localizedDescription)")
            return false
        }
    }

    /// Recovery completes only once the destination shows that goal active again.
    func resumeReservePausedGoal(
        _ recovery: ReservePausedGoal, on tile: SessionID,
        authorize: @escaping @MainActor @Sendable () -> Bool,
    ) async -> Bool {
        guard authorize(), let switched = workspaceSessions.first(where: { $0.id == tile }),
              !scopeStopped(switched), !userPausedGoal(recovery.source), !userPausedGoal(switched)
        else { return false }
        if switched.isClaudeSession {
            // Claude keeps its own goal driver; the handoff carried the objective or it did not.
            return CockpitClaudeGoals.goal(for: tile) != nil
        }
        do {
            let resumed = try await CockpitTypingLock.run(tile) {
                try await resumeReserveGoalThroughRetainedLease(recovery, session: switched, authorize: authorize)
            }
            if resumed, let pause = recovery.quotaPause {
                await orchestration?.consumeQuotaPause(pause.actionID)
            }
            return resumed
        } catch {
            // A failed native confirmation may already have taken effect. Never replay it here.
            return false
        }
    }

    private func resumeReserveGoalThroughRetainedLease(
        _ recovery: ReservePausedGoal, session: WorkspaceSession,
        authorize: @escaping @MainActor @Sendable () -> Bool,
    ) async throws -> Bool {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration,
              let thread = session.threadID, let commands = sessionCommands, let connector = orchestrationConnector,
              let backend = orchestration?.currentContext(forSession: session.id)?.identity,
              session.id == recovery.source.id, session.projectID == recovery.source.projectID,
              thread == recovery.source.threadID, session.path == recovery.source.path,
              session.effectiveHistoryAccountID == recovery.source.effectiveHistoryAccountID,
              let permit = try? CockpitScopeStopLatch.shared.requireWorkAllowed(
                  session: session.id, project: session.projectID,
              ) else { return false }
        let binding = RuntimeSwitchSourceBinding(session)
        let controller = orchestration
        let current: @MainActor @Sendable () -> Bool = {
            authorize() && !Task.isCancelled && CockpitGlobalStopPolicy.shared.isCurrent(permit)
                && !scopeStopped(session) && !userPausedGoal(recovery.source) && !userPausedGoal(session)
                && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                && workspaceSessions.contains { RuntimeSwitchSourceBinding($0) == binding }
                && runtimeStore.runtime(for: session.id) === runtime && runtime.accountID == session.accountID
                && runtime.threadID == thread && runtime.lifecycle.existingProcessIdentity == process
                && runtime.lifecycle.userInputGeneration == input
                && sessionCommands === commands && orchestration === controller
                && orchestration?.currentContext(forSession: session.id)?.identity == backend
                && reservePauseProofIsCurrent(recovery)
        }
        guard current(), let work = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(work, session: session, backend: backend),
        let lease = try await connector.existingRetainedGoalLease(
            accountID: session.accountID, sessionID: session.id,
            historyAccountID: session.effectiveHistoryAccountID, threadID: thread,
        ), lease.sessionID == session.id, lease.accountID == session.accountID,
        lease.historyAccountID == session.effectiveHistoryAccountID, lease.threadID == thread,
        lease.runtimeIdentifier == work.runtimeIdentifier, current() else { return false }
        return try await confirmReserveGoalThroughOriginalWriter(
            recovery, session: session, runtime: runtime, commands: commands, work: work, lease: lease,
            current: current,
        )
    }

    private func reservePauseProofIsCurrent(_ recovery: ReservePausedGoal) -> Bool {
        guard let pause = recovery.quotaPause else { return true } // Captured own reserve-protector effect.
        guard let proof = ReservePausedGoal.proof(recovery.goal) else { return false }
        return orchestration?.confirmedQuotaPause(for: pause.target, goal: proof)?.actionID == pause.actionID
    }

    private func confirmReserveGoalThroughOriginalWriter(
        _ recovery: ReservePausedGoal, session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        commands: SessionCommandCoordinator, work: NativeWorkReadLease, lease: OrchestrationRetainedGoalLease,
        current: @escaping @MainActor @Sendable () -> Bool,
    ) async throws -> Bool {
        let target = await nativeInstructionTarget(session)
        let authorizeEffect: @Sendable () async throws -> Void = { @MainActor in
            guard current() else { throw SessionInputNotWanted() }
            try await work.validateBinding()
            let waiting = try await commands.nativeWaitingSnapshot(
                accountID: session.accountID, threadID: work.threadID,
            )
            guard let fresh = try await work.snapshot(), fresh.goalWasRead, fresh.goal == recovery.goal,
                  fresh.isWorking == false, fresh.activeTurnID == nil, current(),
                  waiting?.threadID == work.threadID, SessionGoalResumeInput.hasNativeIdleEvidence(waiting),
                  await orchestration?.quotaPermitsGoalResume(accountID: session.accountID) == true,
                  current(), runtime.lifecycle.showsLiveScreen,
                  !ClaudeUserInput.typedRecently(runtime.lifecycle.lastUserKeystroke),
                  !questionCenter.all.contains(where: { $0.sessionID == session.id }),
                  !ClaudeActivityMonitor.shared.asksInProse(session.id),
                  ClaudeUnsentMessages.pending[session.id] == nil,
                  ReservePausedGoal.permitsPendingInputs(
                      CockpitWorkerLinks.shared.queuedInputs[session.id, default: []],
                      records: NativeInstructionJournal.shared.records, target: target,
                  ), GoalResumePrompt.isAwaitingResumeConfirmation(runtime.lifecycle.liveScreenText)
                  || SessionGoalResumeInput.isIdleComposer(
                      full: runtime.lifecycle.liveScreenText, typed: runtime.lifecycle.liveTypedScreenText,
                  ) else { throw SessionInputNotWanted() }
            try await lease.validateBinding()
            guard current() else { throw SessionInputNotWanted() }
        }
        // The retained frontend owns the native writer. The lease is read-only here; a second
        // app-server status write would fail with "already has an active writer".
        guard current(), try await waitForGoalResumePrompt(
            session, runtime: runtime, expectedGoal: recovery.goal, current: current,
            lease: lease, authorizeEffect: authorizeEffect,
        ) else { return false }
        return try await confirmReserveGoalActive(recovery.goal, lease: lease, current: current)
    }

    private func confirmReserveGoalActive(
        _ original: CodexThreadGoalSnapshot, lease: OrchestrationRetainedGoalLease,
        current: @MainActor () -> Bool,
    ) async throws -> Bool {
        // Match the existing retained-terminal confirmation window; never repeat the input.
        for _ in 0 ..< 20 {
            guard current(), let after = try await lease.readGoal(), current(),
                  after.createdAt == original.createdAt, after.objective == original.objective,
                  after.tokenBudget == original.tokenBudget else { return false }
            if after.state == .active {
                return true
            }
            guard after.state == .paused else { return false }
            try await Task.sleep(for: .milliseconds(500))
        }
        return false
    }
}
