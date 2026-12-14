import CoreDomain
import Foundation

/// OpenCode and Antigravity (`agy`) tiles have no resource sleep (Claude and Codex rest through
/// `maintainResourceSleep`), so a ready tile kept its TUI and MCP servers below for good. After the
/// same rest interval as the sleep setting it ends the same way an explicit stop does; reopening resumes it.
@MainActor
enum CockpitIdleOpenCodeTiles {
    static var quietSince: [SessionID: Date] = [:]

    /// The interval runs from the first quiet pass; a later input restarts it.
    nonisolated static func isDue(quietSince: Date, lastActivity: Date?, now: Date, quietPeriod: TimeInterval)
        -> Bool {
        now.timeIntervalSince(max(quietSince, lastActivity ?? .distantPast)) >= quietPeriod
    }

    /// Whether a running tile is eligible for idle-process release (OpenCode or Antigravity, not a
    /// project lead, no unreported worker link, and no active unacknowledged external/board worker).
    static func isEligible(
        _ session: WorkspaceSession, link: WorkerLink?, hasActiveExternalWorker: Bool, isProjectLead: Bool,
    ) -> Bool {
        guard session.isOpenCodeSession || session.isAntigravitySession, !isProjectLead else { return false }
        return link?.reported != false && !hasActiveExternalWorker
    }
}

/// The orphan sweep reads processes and the simulator list: once every ten minutes is enough.
@MainActor
enum CockpitOrphanSweep {
    static let interval: TimeInterval = 10 * 60
    static var nextPass = Date.distantPast
    /// Set once the launch restore has run: before, an open tile still waits for its turn to reattach
    /// to its hosted CLI, and ending that CLI would only make the restore start a new one.
    static var restoreSettled = false
}

extension CockpitRootView {
    /// One housekeeping step for every process the Cockpit releases on its own.
    func releaseIdleProcesses(now: Date = Date()) async {
        await reapOrphanBrowsers()
        await stopReleasedWorkerProcesses(now: now)
        await stopIdleOpenCodeTiles(now: now)
        await sweepOrphanProcesses(now: now)
    }

    /// Non-lead OpenCode and Antigravity tiles without open work: no delegation still running, nothing waiting.
    func stopIdleOpenCodeTiles(now: Date = Date()) async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              !CockpitGlobalStopPolicy.shared.isStopped,
              UserDefaults.cockpit.object(forKey: CockpitInactiveSessionDeactivator.enabledKey) as? Bool ?? true
        else { return CockpitIdleOpenCodeTiles.quietSince = [:] }
        var quiet: [SessionID: Date] = [:]
        var due: [(WorkspaceSession, Date)] = []
        let activeExternalTiles = Set(CockpitOrchestratorWorkers.all().values.compactMap {
            $0.isChat == true ? nil : $0.tile.map(SessionID.init(rawValue:))
        }).union(CockpitWorkerLinks.shared.externalLinks.keys)
        let leadIDs = Set(orchestration?.state.settings.projectLeads?.map(\.sessionID) ?? [])
        for session in workspaceSessions where session.isOpenCodeSession || session.isAntigravitySession {
            guard isIdleTileEligible(session, activeExternalTiles: activeExternalTiles, leadIDs: leadIDs) else {
                continue
            }
            let since = CockpitIdleOpenCodeTiles.quietSince[session.id] ?? now
            quiet[session.id] = since
            if CockpitIdleOpenCodeTiles.isDue(
                quietSince: since, lastActivity: lastWorkerInput(session.id), now: now,
                quietPeriod: CockpitInactiveSessionDeactivator.quietPeriod,
            ) {
                due.append((session, since))
            }
        }
        CockpitIdleOpenCodeTiles.quietSince = quiet
        for (session, since) in due.prefix(CockpitReleasedWorkers.batchLimit) {
            let reason = session.isAntigravitySession ? "idle antigravity tile" : "idle opencode tile"
            let stillDue: @MainActor () -> Bool = {
                isIdleTileEligible(session, checkHold: false) && CockpitIdleOpenCodeTiles.isDue(
                    quietSince: since, lastActivity: lastWorkerInput(session.id), now: Date(),
                    quietPeriod: CockpitInactiveSessionDeactivator.quietPeriod,
                )
            }
            if await stopIdleProcess(session, reason: reason, stillDue: stillDue) {
                CockpitIdleOpenCodeTiles.quietSince[session.id] = nil
            }
        }
    }

    private func isIdleTileEligible(
        _ session: WorkspaceSession,
        activeExternalTiles: Set<SessionID>? = nil,
        leadIDs: Set<SessionID>? = nil,
        checkHold: Bool = true,
    ) -> Bool {
        let link = CockpitWorkerLinks.shared.links[session.id]
        let hasExternal = activeExternalTiles?.contains(session.id)
            ?? (CockpitWorkerLinks.shared.externalLinks[session.id] != nil
                || CockpitOrchestratorWorkers.all().values.contains {
                    $0.isChat != true && $0.tile == session.id.rawValue
                })
        let isLead = leadIDs?.contains(session.id)
            ?? (orchestration?.state.settings.projectLeads?.contains { $0.sessionID == session.id } == true)
        guard CockpitIdleOpenCodeTiles.isEligible(
            session, link: link, hasActiveExternalWorker: hasExternal, isProjectLead: isLead,
        ) else { return false }
        if !checkHold {
            return true
        }
        return runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
            && releasedWorkerHold(session, link: link) == nil
    }

    /// The existing explicit stop under the typing lock, after the link, the due condition and the hold
    /// are read again; a Codex thread is also re-read natively, as every other stop does. The tile stays
    /// visible as "gestoppt" and reopens with its history.
    func stopIdleProcess(
        _ session: WorkspaceSession, reason: String, stillDue: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        var ended = false
        let link = CockpitWorkerLinks.shared.links[session.id]
        let allowed: @MainActor () -> Bool = {
            stillDue() && releasedWorkerHold(
                session, link: CockpitWorkerLinks.shared.links[session.id], holdingTypingLock: true,
            ) == nil
        }
        do {
            try await CockpitTypingLock.tryRun(session.id) {
                guard allowed() else { return }
                if !session.isClaudeSession, !session.isOpenCodeSession, !session.isAntigravitySession {
                    guard try await verifiedSessionIdle(session), allowed() else { return }
                }
                try await stopSessionFrontend(session)
                try await endSessionServerIfPresent(session)
                ended = true
            }
        } catch {
            CockpitOrchestrationLog.logger.notice(
                "\(reason, privacy: .public) stop unconfirmed: \(error.localizedDescription, privacy: .public)",
            )
            return false
        }
        guard ended else { return false }
        CockpitRunningSessionMemory.record(previous: [session.id.rawValue], current: [])
        CockpitOrchestrationLog.logger.notice("""
        \(reason, privacy: .public) \(session.id.rawValue.uuidString, privacy: .public) process stopped \
        (delegation \(link?.delegationID ?? "-", privacy: .public), outcome \(
            link?.outcome?.rawValue ?? "-",
            privacy: .public,
        ))
        """)
        return true
    }

    /// Leftovers that are provably the Cockpit's: `opencode serve` in its own account homes without a
    /// client, the retained CLI of a closed tile, and booted simulators while no session works.
    func sweepOrphanProcesses(now: Date = Date()) async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              now >= CockpitOrphanSweep.nextPass else { return }
        CockpitOrphanSweep.nextPass = now.addingTimeInterval(CockpitOrphanSweep.interval)
        await OpenCodeSessionSupport.reapOrphanedServices(protectedAccounts: openCodeAccountsInUse())
        await stopClosedTileFrontends()
        await reportIdleSimulators(now: now)
    }

    /// No running process, no restore or reopen under way; an open tile only after the launch restore,
    /// as a released, due worker that the released-worker hold lets go (focus, input, lead, children).
    func endsDetachedFrontend(
        _ session: WorkspaceSession, decisions: [SessionID: String] = [:], holdingTypingLock: Bool = false,
    ) -> Bool {
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
              !CockpitRestoreInFlight.sessions.contains(session.id),
              CockpitSessionReopenControl.openingTargets[session.id] == nil else { return false }
        guard workspaceTiles.isVisible(session.id) else { return true }
        guard CockpitOrphanSweep.restoreSettled, let link = CockpitWorkerLinks.shared.links[session.id],
              releasedWorkerHold(session, link: link, holdingTypingLock: holdingTypingLock, detached: true) == nil
        else { return false }
        return CockpitReleasedWorkers.isDue(
            link, accepted: link.accepted == true, leadDecision: decisions[session.id],
            lastActivity: releasedWorkerUserInput(session.id), now: Date(),
        )
    }

    /// Accounts whose OpenCode tile runs, restores or opens: their shared home's services stay, since a
    /// live tile may be between two connections. Their leftovers end once the account's tiles rest.
    private func openCodeAccountsInUse() -> Set<String> {
        Set(workspaceSessions.filter { session in
            session.isOpenCodeSession && (runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
                || CockpitRestoreInFlight.sessions.contains(session.id)
                || CockpitSessionReopenControl.openingTargets[session.id] != nil)
        }.map(\.accountID.rawValue.uuidString))
    }

    /// A CLI still hosted by the PTY host while its tile runs nothing: a closed tile (e.g. after a crash
    /// between close and stop), or an open released worker whose tile came back "unavailable".
    private func stopClosedTileFrontends() async {
        let detached = allWorkspaceSessions.filter { endsDetachedFrontend($0) }
        await stopClosedRemoteFrontends(detached)
        guard !detached.isEmpty, let hosted = await Self.hostedFrontendKeys() else { return }
        let decisions = await releasedLeadDecisions(detached.filter { workspaceTiles.isVisible($0.id) })
        // Only the key the stop addresses: a frontend under a former account is not this stop's to end.
        for session in detached where hosted.contains(CockpitPersistentTerminals.retainedFrontendKey(for: session)) {
            do {
                var stopped = false
                try await CockpitTypingLock.tryRun(session.id) {
                    guard endsDetachedFrontend(session, decisions: decisions, holdingTypingLock: true) else { return }
                    try await CockpitPersistentTerminals.stopRetainedFrontend(for: session)
                    stopped = true
                }
                guard stopped else { continue }
                let link = CockpitWorkerLinks.shared.links[session.id]
                CockpitOrchestrationLog.logger.notice("""
                orphan cli of \(
                    workspaceTiles.isVisible(session.id) ? "released worker" : "closed tile",
                    privacy: .public,
                ) \
                \(session.id.rawValue.uuidString, privacy: .public) stopped (delegation \(
                    link?.delegationID ?? "-",
                    privacy: .public,
                ), outcome \(link?.outcome?.rawValue ?? "-", privacy: .public))
                """)
            } catch {
                CockpitOrchestrationLog.logger.notice(
                    "orphan cli stop skipped: \(error.localizedDescription, privacy: .public)",
                )
            }
        }
    }
}
