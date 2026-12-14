import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

extension CockpitRootView {
    func readClaudeGoalTranscript(_ session: WorkspaceSession) async throws -> ClaudeTranscript {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else {
            throw SessionInputNotWanted()
        }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        guard let transcript = await Task.detached(priority: .utility, operation: {
            ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory,
                configurationDirectory: configuration, tailBytes: 300_000,
            )
        }).value else {
            throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
        }
        return transcript
    }

    func readClaudeSessionGoal(_ session: WorkspaceSession) async throws -> SessionGoalSnapshot {
        let transcript = try await readClaudeGoalTranscript(session)
        if let wait = CockpitClaudeGoalWaits.wait(for: session.id) {
            guard wait.matches(session) else { throw SessionInputNotWanted() }
            if transcript.hasActiveGoal, let condition = transcript.goalCondition,
               !CockpitSessionInputs.exactGoal(condition, wait.goal) {
                throw NativeControlError(String(
                    localized: "Das Ziel hat sich geändert; bitte erneut prüfen.",
                    bundle: .main,
                ))
            }
            // Claude found the goal met before the clear took effect, which then only got "No goal set":
            // nothing is left to pause, the goal is achieved.
            if wait.isManual, !transcript.hasActiveGoal,
               transcript.achievedGoal.map({ CockpitSessionInputs.exactGoal($0, wait.goal) }) == true {
                CockpitClaudeGoalWaits.set(nil, for: session.id)
                return .init(state: .complete, objective: wait.goal)
            }
            // A delayed clear receipt can confirm the pause after a previous attempt timed out.
            if wait.isManual, transcript.hasGoalNotice, !transcript.hasActiveGoal, !transcript.isGoalPaused,
               transcript.achievedGoal == nil {
                var confirmed = wait; confirmed.pauseConfirmed = true
                CockpitClaudeGoalWaits.set(confirmed, for: session.id)
            }
            let confirmed = CockpitClaudeGoalWaits.wait(for: session.id)?.pauseConfirmed == true
            return .init(state: wait.isManual && !confirmed ? .pausePending : .paused, objective: wait.goal)
        }
        let state = ClaudeActivityMonitor.goalState(transcript)
        if state == .absent, CockpitClaudeGoals.goal(for: session.id) != nil {
            return .init(state: .unknown, objective: CockpitClaudeGoals.goal(for: session.id))
        }
        return .init(state: state, objective: transcript.goalCondition ?? transcript.achievedGoal)
    }

    func applyClaudeSessionGoal(
        _ action: SessionGoalAction, draft: String, snapshot: SessionGoalSnapshot, session: WorkspaceSession,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
    ) async throws {
        switch action {
        case .pause:
            try await pauseClaudeGoal(snapshot, session: session, stillWanted: stillWanted)
        case .resume:
            if let wait = CockpitClaudeGoalWaits.wait(for: session.id) {
                try await resumeBoundClaudeGoal(wait, in: session, stillWanted: stillWanted)
            } else {
                let transcript = try await readClaudeGoalTranscript(session)
                guard !transcript.isUsageLimited, let goal = snapshot.objective else {
                    throw NativeControlError(String(localized: "Kontingentgrenze", bundle: .main))
                }
                let limit = Date().addingTimeInterval(CockpitSessionInputs.goalDeadline)
                if try await relayGoalResumeMessage(to: session, deadline: limit, stillWanted: stillWanted)
                    == .unavailable {
                    ClaudeGoalChannel.logFallback(
                        action: "goal_resume", session: session, reason: "Claude-Sitzungskanal nicht verfügbar",
                    )
                    try await typeWhenFree(
                        SessionInputSender.cockpit.typed(CockpitClaudeGoals.resumeMessage, claude: true),
                        into: session.id, deadline: CockpitSessionInputs.goalDeadline, stillWanted: stillWanted,
                    )
                }
                guard await confirmGoal(goal, in: session, stillWanted: stillWanted, strict: true) else {
                    throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main))
                }
            }
        case .formulate:
            try await createDraftSessionGoal(draft, snapshot: snapshot, session: session, stillWanted: stillWanted)
        case .inspect: return
        }
    }

    func resumeBoundClaudeGoal(
        _ wait: ClaudeGoalWait, in session: WorkspaceSession, removeWait: Bool = true,
        stillWanted: (@MainActor @Sendable () -> Bool)? = nil,
    ) async throws {
        let binding = SessionGoalBinding(session), runtime = runtimeStore.runtime(for: session.id)
        let process = runtime?.lifecycle.processIdentifier, allowsRelaunch = stillWanted == nil
        let bindingCurrent: @MainActor @Sendable () -> Bool = {
            (stillWanted?() ?? true) && wait.matches(session) && runtimeStore.runtime(for: session.id) === runtime
                && workspaceSessions.contains { binding.matches($0) && $0.permissions == session.permissions }
                && CockpitClaudeGoalWaits.wait(for: session.id) == wait
        }
        let runningCurrent: @MainActor @Sendable (Int32?) -> Bool = { pid in
            bindingCurrent() && runtime?.lifecycle.isRunning == true
                && (pid == nil || runtime?.lifecycle.processIdentifier == pid)
        }
        guard runningCurrent(process) else { throw SessionInputNotWanted() }
        _ = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: session.id, project: session.projectID)
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        let transcript = try await readClaudeGoalTranscript(session)
        guard runningCurrent(process), !transcript.isUsageLimited,
              !transcript.hasActiveGoal || transcript.goalCondition == wait.goal else { throw SessionInputNotWanted() }
        let previous = CockpitClaudeGoals.goal(for: session.id)
        do {
            if !transcript.hasActiveGoal || transcript.isGoalPaused {
                guard !wait.isManual || wait.pauseConfirmed == true else { throw SessionInputNotWanted() }
                _ = try await setSessionGoal(
                    wait.goal, in: session, allowsDriverFallback: false, pinsProcess: !allowsRelaunch,
                    stillWanted: allowsRelaunch ? bindingCurrent : { runningCurrent(process) },
                )
            }
            let activePID = allowsRelaunch ? runtime?.lifecycle.processIdentifier : process
            let stillActive = { runningCurrent(activePID) }
            guard await confirmGoal(wait.goal, in: session, stillWanted: stillActive, strict: true), stillActive()
            else { throw NativeControlError(String(localized: "Zielzustand nicht bestätigt", bundle: .main)) }
            CockpitClaudeGoals.set(wait.goal, for: session.id)
            if removeWait {
                CockpitClaudeGoalWaits.set(nil, for: session.id)
            }
        } catch {
            if bindingCurrent() {
                CockpitClaudeGoals.set(previous, for: session.id)
            }
            throw error
        }
    }

    /// Runs `clear` for a goal not yet ended and watches it: the goal read ended counts at once, even before
    /// its input is confirmed (F7E52D67, 19.11.2026 08:46), and a dialog open before or after the paste holds
    /// the end (`CockpitDeferredGoalClears`), named at once instead of after the input's minutes of retries.
    func clearClaudeGoalOrHold(
        _ session: WorkspaceSession, interruptsTurn: Bool, waitsForTurnEnd: Bool,
        clear: @escaping @MainActor () async throws -> Void,
    ) async throws {
        let current = try await readClaudeSessionGoal(session)
        guard !CockpitSessionGoalEnd.isEnded(current.state) else { return }
        let typing = Task { @MainActor in try await clear() }
        let outcome = await CockpitDeferredGoalClears.watch(typing) { [self] in
            if await (try? readClaudeSessionGoal(session)).map({ CockpitSessionGoalEnd.isEnded($0.state) }) == true {
                return .ended
            }
            return claudeDialogIsOpen(session.id) ? .dialog : nil
        }
        switch outcome {
        case .ended:
            return
        case .dialog, .failed(is ClaudeDialogOpenError):
            throw CockpitDeferredGoalClears.hold(
                session, objective: current.objective, interruptsTurn: interruptsTurn,
                waitsForTurnEnd: waitsForTurnEnd,
            )
        case let .failed(error):
            throw CockpitDeferredGoalClears.named(error)
        }
    }

    private func confirmClaudeGoalClear(_ session: WorkspaceSession, stillWanted: () -> Bool) async -> Bool {
        let until = Date().addingTimeInterval(CockpitSessionInputs.confirmation)
        while Date() < until {
            guard !Task.isCancelled, stillWanted() else { return false }
            if let snapshot = try? await readClaudeSessionGoal(session), [.paused, .complete].contains(snapshot.state) {
                return stillWanted()
            }
            try? await Task.sleep(for: .seconds(3))
        }
        return false
    }

    private func pauseClaudeGoal(
        _ snapshot: SessionGoalSnapshot, session: WorkspaceSession,
        stillWanted: @escaping @MainActor @Sendable () -> Bool,
    ) async throws {
        guard [.active, .pausePending].contains(snapshot.state), let goal = snapshot.objective, !goal.isEmpty else {
            throw SessionInputNotWanted()
        }
        let transcript = try await readClaudeGoalTranscript(session)
        guard stillWanted(), transcript.hasActiveGoal, transcript.goalCondition == goal else {
            throw SessionInputNotWanted()
        }
        let wait = ClaudeGoalWait(
            goal: goal, waitingFor: "Manuell pausiert", since: Date(),
            manual: true, binding: .init(session), pauseConfirmed: false,
        )
        CockpitClaudeGoalWaits.set(wait, for: session.id)
        guard CockpitClaudeGoalWaits.wait(for: session.id) == wait else {
            throw NativeControlError(String(localized: "Zielpause konnte nicht gespeichert werden.", bundle: .main))
        }
        CockpitClaudeGoals.set(nil, for: session.id)
        switch await relaunchClaudeWithGoalCommand(
            "/goal clear", in: session, allowsInterrupt: false, transcript: transcript,
            pinsProcess: true, stillWanted: stillWanted,
        ) {
        case .relaunched: break
        case .blocked: throw SessionInputNotWanted()
        case let .fallback(reason):
            ClaudeGoalChannel.logFallback(action: "goal_pause", session: session, reason: reason)
            try await typeWhenFree(
                "/goal clear", into: session.id, deadline: CockpitSessionInputs.goalDeadline, stillWanted: stillWanted,
            )
        }
        guard await confirmClaudeGoalClear(session, stillWanted: stillWanted) else {
            throw NativeControlError(String(localized: "Zielpause nicht bestätigt", bundle: .main))
        }
    }
}

/// Goal requests from the inbox run in their own tasks, so none holds the goal loop (TC#197).
extension CockpitRootView {
    /// A goal set waits for the tile's free input; in its own task it holds no other tile's request
    /// (TC#197: a clear stayed `queued` while sets for other tiles waited in the same pass).
    func startRunningSessionGoal(
        _ request: CockpitInboxFeature.SessionGoalRequest, session: WorkspaceSession, label: String,
        inbox: DelegationInbox,
    ) {
        guard CockpitRuntimeSwitchQueue.requests[request.id] == nil else { return }
        CockpitDeferredGoalClears.setting.insert(session.id)
        CockpitRuntimeSwitchQueue.start(request.id) {
            defer { CockpitDeferredGoalClears.setting.remove(session.id) }
            await applyRunningSessionGoal(request, session: session, label: label, inbox: inbox)
        }
    }

    /// A claimed clear in its own task, marked at once so a set read in this pass waits for it (`goalEndRuns`).
    /// An end or set already running for the tile goes first; the receipt reads `running` meanwhile.
    func startSessionGoalEnd(
        _ request: CockpitInboxFeature.SessionGoalRequest, admitted: CockpitControlGate.Admitted,
        inbox: DelegationInbox,
    ) {
        guard CockpitRuntimeSwitchQueue.requests[request.id] == nil else { return }
        let tile = runningGoalTile(request.session).session?.id
        tile.map { CockpitDeferredGoalClears.enqueue($0) }
        CockpitRuntimeSwitchQueue.start(request.id) {
            defer { tile.map { CockpitDeferredGoalClears.dequeue($0) } }
            guard await CockpitDeferredGoalClears.waitForRunningWork(on: tile) else {
                let line = CockpitDeferredGoalClears.busyLine
                return await persistGoalRuntimeResult(
                    request, applied: 0, line: line, inbox: inbox, reason: "tile_busy",
                )
            }
            await runSessionGoalEnd(request, admitted: admitted, inbox: inbox)
        }
    }

    /// This pass's goal requests to claim (`claimPlan`); an overtaken set is closed with its own receipt.
    func goalRequestsToClaim(
        _ requests: [CockpitInboxFeature.SessionGoalRequest], inbox: DelegationInbox,
    ) async -> [CockpitInboxFeature.SessionGoalRequest] {
        let plan = CockpitDeferredGoalClears.claimPlan(
            requests, tile: { runningGoalTile($0).session?.id }, ends: clearEndsGoal,
        )
        for set in plan.overtaken where await Task.detached(priority: .utility, operation: {
            (try? inbox.claimSessionGoalRequest(set)) == true
        }).value {
            let line = CockpitDeferredGoalClears.overtakenLine
            await persistGoalRuntimeResult(set, applied: 0, line: line, inbox: inbox)
        }
        return plan.claim
    }

    /// Whether this clear passes the gate and the end rule (`endSessionGoal(for:)`); a refused one overtakes nothing.
    private func clearEndsGoal(_ request: CockpitInboxFeature.SessionGoalRequest) -> Bool {
        guard let admitted = try? CockpitControlGate.admit(request),
              let session = runningGoalTile(request.session).session else { return false }
        // The operator's caller is nil, which still ends any goal; only a thrown refusal ends none.
        let named = Result { try CockpitControlGate.caller(admitted, named: request.caller) }
        guard case let .success(caller) = named else { return false }
        return CockpitSessionGoalEnd.permits(
            target: session.id, caller: caller, links: CockpitWorkerLinks.shared.links,
            projectLead: projectLeadOfWorker(session),
        )
    }
}

struct ClaudeGoalClearHeldByDialog: LocalizedError {
    var errorDescription: String? {
        String(
            localized: """
            Zielende nachgeholt: In der Kachel ist eine Rückfrage oder Berechtigungsabfrage offen. Sie bleibt \
            unbeantwortet; das gespeicherte Ziel ist entfernt, /goal clear folgt einmal nach dem Dialogende.
            """,
            bundle: .main,
        )
    }
}
