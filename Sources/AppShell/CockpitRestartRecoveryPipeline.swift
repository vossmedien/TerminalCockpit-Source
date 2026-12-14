import CockpitInboxFeature
import CoreDomain
import Foundation

/// The launch hold's resolutions (AC-S5): what the hold skipped runs once after the user's release.
extension CockpitRootView {
    /// "Alles fortsetzen": the launch the hold deferred, then everything it held.
    func chooseAutomaticRecovery() {
        guard isPrimaryWindow, recoveryDecisionGate.chooseRestoreSessions() else { return }
        resumeHeldLaunchWork(resumesRememberedSessions: true)
    }

    func chooseSafeRecovery() {
        guard isPrimaryWindow, recoveryDecisionGate.chooseOpenSafely() else { return }
        projectNotice = ProjectNotice(
            title: String(localized: "Sicherer Wiederherstellungsmodus", bundle: .main),
            message: String(localized: "Keine Session wurde automatisch gestartet. ", bundle: .main)
                + String(localized: "Öffne eine Kachel ausdrücklich, wenn du sie resumieren möchtest.", bundle: .main)
                + " " + String(localized: "Wartende Arbeit bleibt angehalten, bis du sie fortsetzt.", bundle: .main),
            needsUser: true,
        )
    }

    /// "Wartende Arbeit fortsetzen" after "Sicher öffnen": the backlog runs, remembered sessions stay closed.
    func releaseHeldLaunchWork() {
        guard isPrimaryWindow, recoveryDecisionGate.releaseHeldWork() else { return }
        resumeHeldLaunchWork(resumesRememberedSessions: false)
    }

    /// What the hold skipped is caught up once; the periodic cycles follow by themselves. The switch
    /// rollback still comes before any restore, as at an ordinary launch.
    private func resumeHeldLaunchWork(resumesRememberedSessions: Bool) {
        startAutomationIfReady()
        Task {
            if CockpitRuntimeSwitchTransactions.rollbackDeferred {
                await recoverInterruptedRuntimeSwitches()
            }
            guard resumesRememberedSessions else {
                if let permit = CockpitGlobalStopPolicy.shared.workPermit() {
                    resumeRememberedCoordinator(permit: permit)
                }
                return
            }
            restoreLastFocusedSessionIfAllowed()
            await resumePreviouslyRunningSessions()
        }
    }

    /// The launch hold names what waits: counted from the stored lists, nothing is claimed.
    func countHeldLaunchWork() {
        guard isPrimaryWindow, recoveryDecisionGate.requiresDecision else { return }
        let remembered = CockpitRunningSessionMemory.isEnabled() ? CockpitRunningSessionMemory.load().count : 0
        let coordinator = orchestration?.state.settings.enabled == true
            && !CockpitRunningSessionMemory.isOrchestrationPausedByUser
            && UserDefaults.cockpit.bool(forKey: CockpitRunningSessionMemory.orchestrationRunningKey)
        let inbox = DelegationInbox.standard
        Task {
            let (approved, requests) = await Task.detached(priority: .utility) {
                (inbox.approvedStartIDs().count, inbox.waitingRequestCount())
            }.value
            recoveryDecisionGate.heldWork = CockpitHeldLaunchWork(
                rememberedSessions: remembered, approvedStarts: approved, delegationRequests: requests,
                coordinatorWasRunning: coordinator,
            )
            await publishLaunchHoldStatus()
        }
    }
}

extension CockpitRootView {
    /// Reattaches each remembered terminal before confirming its own goal.
    func resumePreviouslyRunningSessions() async {
        // The open-tile orphan sweep waits for this pass; only a pending recovery decision or a resume
        // already under way leaves it waiting (`CockpitOrphanSweep.restoreSettled`).
        var settles = true
        defer {
            if settles, isPrimaryWindow {
                CockpitOrphanSweep.restoreSettled = true
            }
        }
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        guard CockpitRunningSessionMemory.isEnabled(), didBootstrapWorkspace, isPrimaryWindow,
              restorePolicy.recoversRememberedSessions
        else {
            let primary = isPrimaryWindow
            let automatic = restorePolicy.recoversRememberedSessions
            settles = !recoveryDecisionGate.requiresDecision
            CockpitOrchestrationLog.logger.notice(
                "restore skipped: primary \(primary, privacy: .public) automatic \(automatic, privacy: .public)",
            )
            return
        }
        guard recoveryDecisionGate.claimLaunchResume() else {
            settles = false
            return
        }
        let remembered = CockpitRunningSessionMemory.load()
        // Independent restores cannot stall the coordinator; only a user pause survives restart.
        resumeRememberedCoordinator(permit: permit)
        // A retained API console can await a question without a saved GUI running-index entry.
        // Adopt only its proven process; it must never fall through to a fresh startup launch.
        await restoreRetainedClaudeAPISessions(permit: permit)
        let sessions = rememberedSessionsToRestore(remembered)
        // `restoreRememberedSession` obtains the original retained-goal lease before it reaches
        // the exact PID/birth reattachment. Do not pre-inspect the host here: filtering verified
        // frontends by focus left every other remembered original process detached after restart.
        // Beside the live tiles: ending a reported worker's process waits for its exit.
        let folderless = rememberedSessionsWithoutFolder(remembered)
        async let folderBack = routeRememberedSessionsWithoutFolder(
            folderless, permit: permit, probe: folderlessRestoreProbe,
        )
        await restoreAndContinueRememberedSessions(sessions, remembered: remembered, permit: permit)
        let returned = await folderBack
        if !returned.isEmpty {
            await restoreAndContinueRememberedSessions(returned, remembered: remembered, permit: permit)
        }
        await sweepOrphanedRestartFrontends(remembered: remembered)
    }

    private func restoreAndContinueRememberedSessions(
        _ sessions: [WorkspaceSession], remembered: Set<UUID>, permit: CockpitGlobalStopPermit,
    ) async {
        let queue = RestartContinuationQueue(capacity: RestartRecoveryPlan.parallelism)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< RestartRecoveryPlan.parallelism {
                group.addTask { [self] in
                    while let session = await queue.next() {
                        guard await CockpitGlobalStopPolicy.shared.isCurrent(permit) else { continue }
                        await continueRememberedCodexSession(
                            session, wasRememberedRunning: remembered.contains(session.id.rawValue), permit: permit,
                        )
                    }
                }
            }
            await runRememberedRestorePhase(sessions) { [self] session in
                await restoreRememberedSession(session, permit: permit)
                await queue.enqueue(session)
            }
            await queue.finish()
            await group.waitForAll()
        }
    }

    private func runRememberedRestorePhase(
        _ sessions: [WorkspaceSession], perform: @escaping @MainActor @Sendable (WorkspaceSession) async -> Void,
    ) async {
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            while next < min(RestartRecoveryPlan.parallelism, sessions.count) {
                let session = sessions[next]
                next += 1
                group.addTask { await perform(session) }
            }
            while await group.next() != nil {
                guard next < sessions.count else { continue }
                let session = sessions[next]
                next += 1
                group.addTask { await perform(session) }
            }
        }
    }

    /// Which sessions a restore reopens, whoever released the hold (click, CLI or a planned restart,
    /// ADR 0059): only those remembered as running, and never past a project stop, a session lock or
    /// a goal the user paused. A retained API console has its own path.
    /// A tile whose own folder is gone is not among them (`routeRememberedSessionsWithoutFolder`).
    func rememberedSessionsToRestore(_ remembered: Set<UUID>) -> [WorkspaceSession] {
        rememberedRestoreCandidates(remembered).filter { !$0.hasRemovedWorkingDirectory }
    }

    /// The same remembered tiles, but found without their own folder when the workspace was built.
    func rememberedSessionsWithoutFolder(_ remembered: Set<UUID>) -> [WorkspaceSession] {
        rememberedRestoreCandidates(remembered).filter(\.hasRemovedWorkingDirectory)
    }

    private func rememberedRestoreCandidates(_ remembered: Set<UUID>) -> [WorkspaceSession] {
        workspaceSessions.filter {
            remembered.contains($0.id.rawValue)
                && !ClaudeAccountsController.shared.isAPI($0.accountID)
                && !scopeStopped($0) && !CockpitManualGoalPauses.holds($0)
        }
    }

    /// Only a pause the user chose keeps the coordinator paused across a restart.
    nonisolated static func resumesRememberedCoordinator(enabled: Bool, paused: Bool, pausedByUser: Bool) -> Bool {
        enabled && paused && !pausedByUser
    }

    func resumeRememberedCoordinator(permit: CockpitGlobalStopPermit) {
        if Self.resumesRememberedCoordinator(
            enabled: orchestration?.state.settings.enabled == true, paused: orchestration?.isPaused == true,
            pausedByUser: CockpitRunningSessionMemory.isOrchestrationPausedByUser,
        ) {
            Task {
                guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
                await resumeOrchestration(stillWanted: {
                    CockpitGlobalStopPolicy.shared.isCurrent(permit)
                }, restoreInactiveSelections: false)
            }
        }
    }
}

extension CockpitRootView {
    /// The holds are those of every detached released worker (`stopClosedTileFrontends`): lead, open
    /// input, question, focus, reopened, own workers. A turn the last run left at work is not cut either.
    var folderlessRestoreProbe: FolderlessRestoreProbe {
        .init(isVisible: { workspaceTiles.isVisible($0) }, hold: { session, locked in
            guard !CockpitTurnContinuation.atLaunch.contains(session.id.rawValue) else { return "turn at work" }
            let link = CockpitWorkerLinks.shared.links[session.id]
            return releasedWorkerHold(session, link: link, holdingTypingLock: locked, detached: true)
        }, repository: { workerRepository($0, link: nil) })
    }

    /// Settles each tile without a restore; returns those whose folder is back, which restore as before.
    func routeRememberedSessionsWithoutFolder(
        _ sessions: [WorkspaceSession], permit: CockpitGlobalStopPermit, probe: FolderlessRestoreProbe,
    ) async -> [WorkspaceSession] {
        guard !sessions.isEmpty else { return [] }
        // The mark is from the workspace build; only a folder still missing now is this rule's.
        let existing = await probe.existingPaths(Set(sessions.map(\.path)))
        let gone = sessions.filter { !existing.contains($0.path) }
        // One inventory for all of them; nil rules no process out.
        let hostedKeys = gone.isEmpty ? [] : await probe.hostedKeys()
        for session in gone {
            guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { break }
            await settleRememberedSessionWithoutFolder(session, hostedKeys: hostedKeys, probe: probe)
        }
        return sessions.filter { existing.contains($0.path) }
    }

    private func settleRememberedSessionWithoutFolder(
        _ session: WorkspaceSession, hostedKeys: Set<String>?, probe: FolderlessRestoreProbe,
    ) async {
        guard !CockpitResourceComposition.shared.blocksPassiveRestore(session.id) else { return }
        guard probe.isVisible(session.id) else {
            // As in `restoreRememberedSession`: a restart entry needs a tile.
            return CockpitRunningSessionMemory.record(previous: [session.id.rawValue], current: [])
        }
        let reported = await isReportedWorkerWithoutFolder(session, probe: probe)
        guard isStillWithoutFolder(session) else { return }
        // Only the key the stop addresses: a frontend under a former account is not this stop's to end.
        let ends = reported && probe.hold(session, false) == nil
            && hostedKeys?.contains(CockpitPersistentTerminals.retainedFrontendKey(for: session)) == true
        let route = FolderlessRestoreRoute.resolve(
            endsProcess: ends, hostsProcess: hostedKeys.map { Self.hostsFrontend($0, of: session) },
        )
        var outcome = route.rawValue, forgets = route.forgetsRestartEntry
        if route == .endReportedWorker {
            let ended = await endReportedWorkerFrontend(session, probe: probe)
            // Held under the lock or the end failed: its entry stays and the next start looks again.
            (outcome, forgets) = ended ? (outcome, forgets) : ("reported worker, process not ended", false)
        }
        if forgets {
            CockpitRunningSessionMemory.record(previous: [session.id.rawValue], current: [])
        }
        let id = session.id.rawValue.uuidString
        CockpitOrchestrationLog.logger.notice(
            "restore of \(id, privacy: .public) skipped, reason worktree_missing, \(outcome, privacy: .public)",
        )
    }

    /// Under the typing lock, as every other stop of a detached frontend; the tile is read once more.
    private func endReportedWorkerFrontend(_ session: WorkspaceSession, probe: FolderlessRestoreProbe) async -> Bool {
        do {
            return try await CockpitTypingLock.tryRun(session.id) {
                guard isStillWithoutFolder(session), probe.hold(session, true) == nil else { return false }
                try await probe.endFrontend(session)
                return true
            }
        } catch {
            return false
        }
    }

    /// What `closeWorkerTilesWithoutWorktree` takes as reported: a link's own worktree, or an external
    /// agent's worktree tile whose receipt reported for this very tile.
    private func isReportedWorkerWithoutFolder(
        _ session: WorkspaceSession, probe: FolderlessRestoreProbe,
    ) async -> Bool {
        if let link = CockpitWorkerLinks.shared.links[session.id] {
            return link.reported && CockpitRemovedWorktrees.isOwnWorktree(session, link: link)
        }
        guard let id = CockpitRemovedWorktrees.delegationID(ofWorktree: session.path),
              CockpitRemovedWorktrees.isWorkerWorktree(session, link: nil, repository: probe.repository(session))
        else { return false }
        return await CockpitRemovedWorktrees.isReportedExternalWorker(session, receipt: probe.receipt(id))
    }

    /// The tile as it is after the reads: repaired, closed, stopped or opened meanwhile, it is not routed.
    private func isStillWithoutFolder(_ session: WorkspaceSession) -> Bool {
        workspaceSessions.contains {
            $0.id == session.id && $0.path == session.path && $0.hasRemovedWorkingDirectory
        } && !scopeStopped(session) && !CockpitManualGoalPauses.holds(session)
            && !CockpitRunningSessionMemory.isTerminating && !CockpitRestoreInFlight.sessions.contains(session.id)
            && CockpitSessionReopenControl.openingTargets[session.id] == nil
            && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true
    }
}
