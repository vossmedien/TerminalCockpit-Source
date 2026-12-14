import CockpitInboxFeature
import CodexAPI
import CoreDomain
import OrchestrationFeature
import SessionFeature

enum RestartNativeGoalResume {
    static func requiresPromptConfirmation(_ goal: CodexThreadGoalSnapshot) -> Bool {
        goal.state == .blocked
    }

    static func permitsAutomaticFrontendRestore(
        _ goal: CodexThreadGoalSnapshot?, isProjectLead: Bool = false,
    ) -> Bool {
        // A lead remains available after its task ends. This authorizes only its retained frontend.
        if isProjectLead {
            return true
        }
        guard let goal else { return false }
        return [.active, .paused, .blocked, .usageLimited].contains(goal.state)
    }

    static func rememberedBlockedGoalIDs(
        observations: [CockpitNativeGoalObservation.Observation], originallyRunning: Set<SessionID>,
    ) -> Set<SessionID> {
        Set(observations.compactMap { observation in
            guard observation.goal?.state == .blocked,
                  originallyRunning.contains(observation.reference.sessionID) else { return nil }
            return observation.reference.sessionID
        })
    }

    static func permits(
        _ goal: CodexThreadGoalSnapshot, session: WorkspaceSession,
        restart: GoalResumeAuthorization?, wasRememberedRunning: Bool,
        userInputGeneration: UInt64, hasNewInput: Bool,
    ) -> Bool {
        guard userInputGeneration == 0 else { return false }
        switch goal.state {
        case .paused:
            // A paused goal needs the shutdown receipt of its prior active state.
            return restart?.matches(session, goal: goal) == true
        case .blocked:
            // The agent blocked it itself; only new input for it may resume it after a restart.
            return hasNewInput && wasRememberedRunning && restart?.observedState == .blocked
                && restart?.matches(session, goal: goal) == true
        case .usageLimited:
            // Usage recovery is limited to the rechecked original running binding.
            return wasRememberedRunning
        default:
            return false
        }
    }
}

/// What a remembered tile whose own folder is gone gets instead of a restore (TC#27). Its launch can
/// only fail on the missing folder, and the entry it kept brought the same failure back at every
/// start (build 1956: 14 lines "restore of … failed, recovery none"). The value is its log word.
enum FolderlessRestoreRoute: String, Equatable {
    /// A reported worker nothing holds: nothing starts, its host process ends, the close rule takes the tile.
    case endReportedWorker = "reported worker, process ended"
    /// A process the host still runs or cannot rule out, of an open task or of a reported worker
    /// something holds: left as it is. Its entry stays, so a later start still finds it.
    case keepHostedProcess = "process kept"
    /// No process: the tile stays on "Ordner entfernt".
    case stay = "no process"

    static func resolve(endsProcess: Bool, hostsProcess: Bool?) -> Self {
        guard hostsProcess != false else { return .stay }
        return endsProcess ? .endReportedWorker : .keepHostedProcess
    }

    var forgetsRestartEntry: Bool {
        self != .keepHostedProcess
    }
}

/// What the routing reads and ends outside the workspace; a test answers for tiles, host and inbox.
struct FolderlessRestoreProbe {
    var isVisible: @MainActor (SessionID) -> Bool
    /// Why a reported worker keeps its process; the flag says that the caller holds the typing lock.
    var hold: @MainActor (WorkspaceSession, Bool) -> String?
    var repository: @MainActor (WorkspaceSession) -> String
    var existingPaths: @MainActor (Set<String>) async -> Set<String> = {
        await ProjectReachability.existingPaths($0)
    }

    /// Nil when a host may exist but its list is unreadable.
    var hostedKeys: @MainActor () async -> Set<String>? = { await CockpitRootView.hostedFrontendKeys() }
    var receipt: @MainActor (String) async -> ExternalDelegationReceipt? = { id in
        let inbox = DelegationInbox.standard
        return await Task.detached(priority: .utility) { inbox.agentReceipt(id: id) }.value
    }

    var endFrontend: @MainActor (WorkspaceSession) async throws -> Void = { session in
        try await CockpitPersistentTerminals.stopRetainedFrontend(for: session)
        // The tile read "läuft, nicht verbunden" from the host's inventory (TC#66).
        CockpitWriterClaimObservation.refreshHostKeys(force: true)
    }
}

extension CockpitRootView {
    func restoreRememberedSession(_ session: WorkspaceSession, permit: CockpitGlobalStopPermit) async {
        guard !CockpitResourceComposition.shared.blocksPassiveRestore(session.id) else { return }
        guard workspaceTiles.isVisible(session.id) else {
            CockpitRunningSessionMemory.record(previous: [session.id.rawValue], current: [])
            return
        }
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit), !scopeStopped(session),
              !CockpitManualGoalPauses.holds(session),
              CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
              runtimeStore.materialize(session)?.lifecycle.isRunning != true else { return }
        if !session.isClaudeSession, await !permitsAutomaticCodexFrontendRestore(session) {
            return
        }
        let sourceBinding = RuntimeSwitchSourceBinding(session)
        await restore(
            session, focusAfterRestore: false,
            reviewedPermissions: requiresImportedSessionReview(session) ? session.permissions : nil,
            stillWanted: { candidate in
                CockpitGlobalStopPolicy.shared.isCurrent(permit)
                    && !scopeStopped(candidate) && !CockpitManualGoalPauses.holds(candidate)
                    && CockpitAccountWorkReserve.shared.blocked[candidate.accountID] == nil
                    && candidate.id == session.id && candidate.projectID == session.projectID
                    && candidate.accountID == session.accountID && candidate.threadID == session.threadID
                    && candidate.effectiveHistoryAccountID == session.effectiveHistoryAccountID
                    && workspaceSessions.contains { RuntimeSwitchSourceBinding($0) == sourceBinding }
            },
            continuesRestoredWork: !isProjectLeadTile(session.id),
            existingRetainedOnly: !session.isClaudeSession,
        )
    }

    /// A remembered tile may reattach only its exact retained frontend. A proven terminal
    /// Goal stays detached; without an original Goal backend, the frontend can be shown but
    /// Goal observation and continuation remain unknown until that backend is available.
    private func permitsAutomaticCodexFrontendRestore(_ session: WorkspaceSession) async -> Bool {
        guard !session.isClaudeSession, let threadID = session.threadID else { return false }
        if isProjectLeadTile(session.id) {
            return RestartNativeGoalResume.permitsAutomaticFrontendRestore(nil, isProjectLead: true)
        }
        guard let connector = orchestrationConnector else { return true }
        do {
            guard let lease = try await connector.existingRetainedGoalLease(
                accountID: session.accountID, sessionID: session.id,
                historyAccountID: session.effectiveHistoryAccountID, threadID: threadID,
            ) else { return true }
            guard let goal = try await lease.readGoal() else { return true }
            return RestartNativeGoalResume.permitsAutomaticFrontendRestore(
                goal, isProjectLead: isProjectLeadTile(session.id),
            )
        } catch {
            return true
        }
    }

    func continueRememberedCodexSession(
        _ session: WorkspaceSession, wasRememberedRunning: Bool,
        permit: CockpitGlobalStopPermit,
    ) async {
        guard !session.isClaudeSession, !isProjectLeadTile(session.id), let threadID = session.threadID,
              let connector = orchestrationConnector,
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration else { return }
        // Keep a dead frontend and its draft for bound recovery.
        if CodexScreenActivity.hasFailedEndpoint(runtime.lifecycle.liveScreenText) {
            return
        }
        let binding = RuntimeSwitchSourceBinding(session)
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && CockpitGlobalStopPolicy.shared.isCurrent(permit)
                && !scopeStopped(session) && !CockpitManualGoalPauses.holds(session)
                && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                && workspaceSessions.contains { RuntimeSwitchSourceBinding($0) == binding }
                && runtimeStore.runtime(for: session.id) === runtime && runtime.accountID == session.accountID
                && runtime.threadID == threadID && runtime.lifecycle.existingProcessIdentity == process
                && runtime.lifecycle.userInputGeneration == input
        }
        do {
            guard current(), let lease = try await connector.existingRetainedGoalLease(
                accountID: session.accountID, sessionID: session.id,
                historyAccountID: session.effectiveHistoryAccountID, threadID: threadID,
            ) else { return }
            try await lease.validateBinding()
            guard current() else { return }
            let goal = try await lease.readGoal()
            guard current() else { return }
            guard let goal else {
                if CockpitTurnContinuation.claim(session.id) {
                    continueInterruptedCodexTurn(session.id)
                }
                return
            }
            guard [.paused, .blocked, .usageLimited].contains(goal.state) else { return }
            await resumeRememberedNativeGoal(
                session, goal: goal, lease: lease, wasRememberedRunning: wasRememberedRunning,
                permit: permit,
            )
        } catch { return }
    }

    @discardableResult
    func resumeRememberedNativeGoal(
        _ session: WorkspaceSession, goal: CodexThreadGoalSnapshot,
        lease: OrchestrationRetainedGoalLease? = nil, wasRememberedRunning: Bool,
        permit: CockpitGlobalStopPermit, fromGlobalStop: Bool = false,
    ) async -> Bool {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity,
              let input = runtime.lifecycle.userInputGeneration,
              let threadID = session.threadID else { return false }
        let binding = RuntimeSwitchSourceBinding(session)
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && CockpitGlobalStopPolicy.shared.isCurrent(permit)
                && !scopeStopped(session) && !CockpitManualGoalPauses.holds(session)
                && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                && workspaceSessions.contains { RuntimeSwitchSourceBinding($0) == binding }
                && runtimeStore.runtime(for: session.id) === runtime && runtime.accountID == session.accountID
                && runtime.threadID == threadID && runtime.lifecycle.existingProcessIdentity == process
                && runtime.lifecycle.userInputGeneration == input
        }
        guard current(), await orchestration?.quotaPermitsGoalResume(accountID: session.accountID) ?? true,
              current() else { return false }
        let authorization = takeRestoreGoalAuthorization(session, goal: goal, fromGlobalStop: fromGlobalStop)
        guard !fromGlobalStop || authorization != nil, RestartNativeGoalResume.permits(
            goal, session: session, restart: authorization,
            wasRememberedRunning: wasRememberedRunning, userInputGeneration: input,
            hasNewInput: hasNewInputForBlockedGoal(session),
        ) else { return false }
        if RestartNativeGoalResume.requiresPromptConfirmation(goal) {
            return await confirmRememberedPausedGoal(
                session,
                goal: goal,
                authorization: authorization,
                lease: lease,
                current: current,
            )
        }
        guard let lease else { return false }
        return await resumeRememberedGoalThroughRetainedBackend(
            session, goal: goal, lease: lease, current: current,
        )
    }

    private func resumeRememberedGoalThroughRetainedBackend(
        _ session: WorkspaceSession, goal: CodexThreadGoalSnapshot,
        lease: OrchestrationRetainedGoalLease, current: @escaping @MainActor @Sendable () -> Bool,
    ) async -> Bool {
        do {
            let controller = orchestration
            guard try await lease.reactivate(expectedGoal: goal, authorize: { @MainActor in
                guard current(), await controller?.quotaPermitsGoalResume(accountID: session.accountID) == true,
                      current() else { throw SessionInputNotWanted() }
            }), current(), let after = try await lease.readGoal(), after.createdAt == goal.createdAt,
            after.objective == goal.objective, after.tokenBudget == goal.tokenBudget,
            after.state == .active, current()
            else { return false }
            CockpitRunningSessionMemory.forgetActiveGoal(session.id.rawValue)
            CockpitRunningSessionMemory.forgetObservedActiveGoal(session.id.rawValue)
            return true
        } catch {
            return false
        }
    }

    private func takeRestoreGoalAuthorization(
        _ session: WorkspaceSession, goal: CodexThreadGoalSnapshot, fromGlobalStop: Bool,
    ) -> GoalResumeAuthorization? {
        if fromGlobalStop {
            return CockpitGlobalStopGoalMemory.take(session: session, goal: goal)
        }
        return [.paused, .blocked].contains(goal.state)
            ? CockpitRunningSessionMemory.takeGoalAuthorization(session.id.rawValue) : nil
    }

    private func confirmRememberedPausedGoal(
        _ session: WorkspaceSession, goal: CodexThreadGoalSnapshot,
        authorization: GoalResumeAuthorization?, lease: OrchestrationRetainedGoalLease?,
        current: @escaping @MainActor @Sendable () -> Bool,
    ) async -> Bool {
        do {
            guard let lease, authorization?.matches(session, goal: goal) == true,
                  let runtime = runtimeStore.runtime(for: session.id) else { return false }
            let controller = orchestration
            return try await waitForGoalResumePrompt(
                session, runtime: runtime, expectedGoal: goal, current: current, lease: lease,
                authorizeEffect: { @MainActor in
                    guard current(), await controller?.quotaPermitsGoalResume(accountID: session.accountID) == true,
                          current() else { throw SessionInputNotWanted() }
                },
            )
        } catch {
            return false
        }
    }
}
