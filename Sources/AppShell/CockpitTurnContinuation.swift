import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

/// A restart ends every turn, and nothing resumes it: `--resume` only reopens the conversation.
/// Sessions are recorded while they work, and after the restore the Cockpit asks exactly these
/// to go on, as the user would; an open terminal that idled before the restart stays idle.
@MainActor
enum CockpitTurnContinuation {
    static let key = "cockpit.restore.active-turn-session-ids"
    /// 2 since every provider's sessions are recorded; builds before 29.09. recorded Codex only.
    static let versionKey = "cockpit.restore.active-turn-version"
    /// The sessions recorded by the previous run, read before this run records its own.
    static let atLaunch: Set<UUID> = load()
    /// Whether the previous run recorded every provider. After an update from a build that did
    /// not, the transcript alone decides once, as it did there.
    static let atLaunchCoversAll = UserDefaults.cockpit.integer(forKey: versionKey) >= 2
    private static var claimed: Set<UUID> = []
    /// Sessions this run stopped mid-work to relaunch them (a model switch); they go on as well.
    static var cutOff: Set<UUID> = []
    /// Installed by the running cockpit: the last record before quitting, since the periodic one
    /// may be half a minute old and miss a turn that just started.
    static var beforeTermination: (() -> Void)?

    static func record(_ sessionIDs: Set<SessionID>, defaults: UserDefaults = .cockpit) {
        guard !CockpitRunningSessionMemory.isTerminating else { return }
        _ = (atLaunch, atLaunchCoversAll)
        let recorded = sessionIDs.map(\.rawValue.uuidString).sorted()
        // A repeated read must not redraw every AppStorage consumer in the window.
        if defaults.stringArray(forKey: key) != recorded {
            defaults.set(recorded, forKey: key)
        }
        if defaults.integer(forKey: versionKey) != 2 {
            defaults.set(2, forKey: versionKey)
        }
    }

    /// Tiles whose running execution the quit itself ended (OpenCode, K3): they go on like a session
    /// that worked. That includes one that waited at a question or an approval: the interrupt cancels
    /// it, and `recordActiveTurns` leaves waiting sessions out. Written while terminating, on top of
    /// the last record; a tile that was not interrupted is never added.
    static func recordInterrupted(_ tiles: Set<UUID>, defaults: UserDefaults = .cockpit) {
        guard !tiles.isEmpty else { return }
        defaults.set(load(defaults).union(tiles).map(\.uuidString).sorted(), forKey: key)
    }

    static func load(_ defaults: UserDefaults = .cockpit) -> Set<UUID> {
        Set((defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:)))
    }

    /// True once for a session that worked when the Cockpit quit: only its first restore goes on.
    /// Later restores (a tile coming into view, the coordinator, a CLI update) never type it again.
    /// A session the previous run did not record at all (`covered` false) is left to its transcript.
    static func claim(_ id: SessionID, recorded: Set<UUID> = atLaunch, covered: Bool = true) -> Bool {
        guard !CockpitGlobalStopPolicy.shared.isStopped else { return false }
        if cutOff.remove(id.rawValue) != nil {
            return true
        }
        return (recorded.contains(id.rawValue) || !covered) && claimed.insert(id.rawValue).inserted
    }

    /// A session in a turn goes on, one with background work too where that work ends with its
    /// process; one whose active native goal resumes it by itself needs nothing.
    static func continues(
        _ activity: SidebarSessionActivity, traits: RuntimeRestartTraits, nativeGoalActive: Bool,
    ) -> Bool {
        if traits.nativeGoalResumes, nativeGoalActive {
            return false
        }
        return traits.backgroundEndsWithProcess ? activity.isBusy : activity == .working
    }

    /// Join the existing restore, then use the bounded input queue; never poll or retry an answer.
    static func recoverWhenRestored(
        _ sessionID: SessionID, stillWanted: @MainActor () -> Bool,
        recover: @MainActor () async throws -> Void,
    ) async throws {
        guard stillWanted() else { throw SessionInputNotWanted() }
        await CockpitRestoreInFlight.wait(for: sessionID)
        guard stillWanted() else { throw SessionInputNotWanted() }
        try await CockpitTypingLock.run(sessionID, until: Date().addingTimeInterval(60)) {
            guard stillWanted() else { throw SessionInputNotWanted() }
            try await recover()
        }
    }
}

extension CockpitRootView {
    /// The existing native control actions and restore share one guarded confirmation path.
    func confirmGoalResumeWhenPrompted(
        _ sessionID: SessionID, stillWanted: (@MainActor @Sendable () -> Bool)? = nil,
        expectedGoal: CodexThreadGoalSnapshot? = nil, explicitlyResumesGoal: Bool = false,
    ) {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }),
              let permit = try? CockpitScopeStopLatch.shared.requireWorkAllowed(
                  session: sessionID, project: session.projectID,
              ) else { return }
        let binding = RuntimeSwitchSourceBinding(session)
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && (stillWanted?() ?? true) && CockpitGlobalStopPolicy.shared.isCurrent(permit)
                && !scopeStopped(session) && !CockpitManualGoalPauses.holds(session)
                && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                && workspaceSessions.contains { RuntimeSwitchSourceBinding($0) == binding }
        }
        Task {
            do {
                var confirmed = false
                try await CockpitTurnContinuation.recoverWhenRestored(sessionID, stillWanted: current) {
                    confirmed = try await recoverGoalAfterRestart(
                        sessionID, stillWanted: current, expectedGoal: expectedGoal,
                        explicitlyResumesGoal: explicitlyResumesGoal,
                    )
                }
                if !confirmed {
                    CockpitOrchestrationLog.logger.notice(
                        "native goal resume not confirmed: \(sessionID.rawValue, privacy: .public)",
                    )
                }
            } catch {
                CockpitOrchestrationLog.logger.notice(
                    "native goal resume held: \(sessionID.rawValue, privacy: .public)",
                )
            }
        }
    }

    /// Sessions in a turn right now, for the continuation after a restart. Under the launch hold the
    /// previous run's record stays as it is: nothing runs yet, and an empty record would erase it.
    func recordActiveTurns() {
        guard !recoveryDecisionGate.holdsAutomaticWork else { return }
        let snapshots = orchestration?.nativeDisplaySnapshots(observedAfter: Date().addingTimeInterval(-90)) ?? [:]
        // One walk of the tasks for every Claude session (per session it scanned all tasks: 1711
        // sample, `claudeAwaitsDecision` ~1 % of the main thread from this pass alone).
        let decisions = claudeDecisionSessionIDs()
        CockpitTurnContinuation.record(Set(workspaceSessions.lazy
                .filter { session in
                    let snapshot = snapshots[session.id].flatMap {
                        OrchestrationCurrentSession.matches($0.identity, session) ? $0 : nil
                    }
                    return CockpitTurnContinuation.continues(
                        sidebarActivity(for: session, snapshots: snapshots, decisions: decisions),
                        traits: RuntimeProviderCatalog.restartTraits(ofAccount: session.accountID),
                        nativeGoalActive: freshGoalStatus(for: session, snapshot: snapshot) ==
                            "active",
                    )
                }
                .map(\.id)))
    }

    /// A Codex session that worked when the Cockpit quit is asked to go on via its app-server
    /// (`turn/start`) or marked fallback when no backend exists.
    func continueInterruptedCodexTurn(_ sessionID: SessionID) {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        let store = runtimeStore
        Task {
            for _ in 0 ..< 180 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
                if await attemptCodexTurnContinuation(sessionID, permit: permit, store: store) {
                    return
                }
            }
        }
    }

    private func attemptCodexTurnContinuation(
        _ sessionID: SessionID, permit: CockpitGlobalStopPermit, store: WorkspaceSessionRuntimeStore,
    ) async -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }),
              let thread = session.threadID, let commands = sessionCommands,
              !scopeStopped(session), !CockpitManualGoalPauses.holds(session),
              CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
              let lifecycle = store.runtime(for: sessionID)?.lifecycle, lifecycle.isRunning else { return false }
        let screen = lifecycle.liveScreenText
        if GoalResumePrompt.isAwaitingResumeConfirmation(screen) {
            confirmGoalResumeWhenPrompted(sessionID)
            return true
        }
        guard !screen.localizedCaseInsensitiveContains("resume paused goal"),
              codexCanContinue(session, lifecycle: lifecycle, screen: screen) else { return false }
        let binding = RuntimeSwitchSourceBinding(session)
        let process = lifecycle.existingProcessIdentity
        let stillCurrent: @MainActor () -> Bool = {
            CockpitGlobalStopPolicy.shared.isCurrent(permit) && !scopeStopped(session)
                && !CockpitManualGoalPauses.holds(session)
                && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                && workspaceSessions.contains(where: { RuntimeSwitchSourceBinding($0) == binding })
                && store.runtime(for: sessionID)?.lifecycle === lifecycle
                && lifecycle.existingProcessIdentity == process
        }
        do {
            guard try await commands.readThreadGoal(accountID: session.accountID, threadID: thread) == nil,
                  try await !commands.nativeTurnIsActive(accountID: session.accountID, threadID: thread),
                  stillCurrent() else { return true }
        } catch { return true }
        return await dispatchCodexContinuation(session, screen: screen, store: store, stillCurrent: stillCurrent)
    }

    private func codexCanContinue(
        _ session: WorkspaceSession, lifecycle: TerminalLifecycleController, screen: String,
    ) -> Bool {
        if screen.contains("›") {
            return true
        }
        return orchestration?.currentContext(forSession: session.id).map { !$0.usesTerminalInput } == true
            || CockpitPersistentTerminals.hasSessionServer(for: session)
            || CockpitPersistentTerminals.needsManagedBackendReattachment(
                for: session, process: lifecycle.existingProcessIdentity,
            )
    }

    private func dispatchCodexContinuation(
        _ session: WorkspaceSession, screen: String, store: WorkspaceSessionRuntimeStore,
        stillCurrent: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        let marked = SessionInputSender.cockpit.typed(Self.continueAfterRestartMessage, claude: false)
        switch await deliverCodexTextOverAppServer(marked, to: session, stillWanted: stillCurrent) {
        case let .accepted(turnID):
            let id = session.id.rawValue.uuidString
            CockpitOrchestrationLog.logger.notice(
                "codex continuation over app-server session=\(id, privacy: .public) turn=\(turnID, privacy: .public)",
            )
            return true
        case .deferred:
            return false
        case .unconfirmed:
            return true
        case let .fallback(reason):
            guard screen.contains("›") else { return false }
            noteCodexTypedFallback(context: "turn-continuation", session: session, reason: reason)
            try? await Self.typeIntoClaude(marked, sessionID: session.id, store: store)
            return true
        }
    }
}
