import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// `lastInputAt` is the 15 s retry throttle (queue, notes, legacy recovery), so failed, rejected and unclear
/// attempts all write it. The watchdog therefore does not read it: a lead with a hanging input would look
/// active on every retry and never be woken (TC#148). It reads the journal's proof that a turn took an
/// input; whatever else reached a session shows in its transcript or view.
@MainActor
enum CockpitProvenDeliveries {
    /// The last input a session's own turn proves it took; none while an input still waits for it.
    static func lastDelivery(to session: SessionID, queued: Bool) -> Date? {
        guard !queued else { return nil }
        return NativeInstructionJournal.shared.records.values.lazy
            .filter { $0.receipt.target.sessionID == session }
            .filter { CockpitProjectLeadHandback.provesDelivery($0.receipt) }
            .map(\.receipt.updatedAt).max()
    }
}

/// What the watchdog reads per sweep. Only visible tiles count: a tile the user closed is not stalled work.
extension CockpitRootView {
    func stallGuardTiles(now: Date, idleLimit: TimeInterval) async -> [CockpitStallGuard.Tile] {
        let statuses = sessionPresentationFacts().statuses
        var tiles: [CockpitStallGuard.Tile] = []
        for session in workspaceSessions where workspaceTiles.isVisible(session.id)
            && !scopeStopped(session)
            && (stallGuardGoalOpen(session) || stallGuardPausedByCockpit(session)) {
            let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
            var tile = CockpitStallGuard.Tile(
                id: session.id, label: "\(session.project) · \(session.session)", projectID: session.projectID,
                isClaude: session.isClaudeSession,
            )
            tile.running = lifecycle?.isRunning == true
            tile.pausedByCockpit = stallGuardPausedByCockpit(session)
            tile.busy = statuses[session.id]?.isBusy == true || stallGuardInFlight(session.id)
                || ClaudeActivityMonitor.shared.working.contains(session.id)
            tile.waitsForUser = statuses[session.id] == .waiting || waitsForUser(session.id)
            tile.lastActivity = await stallGuardLastActivity(session)
            tile.stop = stallGuardStop(session, running: tile.running, lastActivity: tile.lastActivity)
            // Deliberately stopped tiles/projects are resting by user choice, not stalled work (TC#320).
            if tile.stop != nil {
                continue
            }
            tile.accountEmpty = stallGuardAccountEmpty(session.accountID, session: session.id)
            tile.ownedBy = stallGuardOwner(session)
            // A running Claude goal is the minute watchdog's (`CockpitClaudeWatchdog`): a second push would
            // reset its backoff and loop with it. The sweep only names it when that has not moved it.
            if tile.isClaude, tile.running {
                tile.ownedBy = tile.ownedBy ?? String(
                    localized: "Der Claude-Ziel-Wächter stößt sie an, ohne dass sie weiterarbeitet.", bundle: .main,
                )
            }
            // A running Claude goal may loop or lack its Cockpit tools however busy it looks (TC#52).
            if tile.isClaude, tile.running, let turn = await stallGuardClaudeTurn(session) {
                (tile.toolsLostSince, tile.goalLoop) = await stallGuardLoopAndTools(session, turn: turn)
            }
            // Only a tile already silent long enough costs a transcript read.
            if tile.isClaude, let last = tile.lastActivity, now.timeIntervalSince(last) >= idleLimit,
               let turn = await stallGuardClaudeTurn(session) {
                tile.waitsForUser = tile.waitsForUser || turn.turnEndRequest != nil
                tile.ownedBy = tile.ownedBy ?? stallGuardClaudeOwner(session, turn: turn, running: tile.running)
            }
            tiles.append(tile)
        }
        return tiles
    }

    func stallGuardDelegations() async -> [CockpitStallGuard.Delegation] {
        let inbox = DelegationInbox.standard
        let receipts = await Task.detached(priority: .utility) { inbox.recentReceipts(limit: .max) }.value
        var delegations: [CockpitStallGuard.Delegation] = []
        for receipt in receipts {
            switch receipt.state {
            case .forwarded:
                if let forwarded = stallGuardForwarded(receipt) {
                    delegations.append(forwarded)
                }
            case .started:
                if let started = await stallGuardStarted(receipt) {
                    delegations.append(started)
                }
            default: continue
            }
        }
        return delegations
    }

    /// An open goal of any provider: Claude's stored goal, Codex's native goal (read or still an open task
    /// when the process is gone), OpenCode's goal state. A goal the user paused or set to wait is no stall.
    func stallGuardGoalOpen(_ session: WorkspaceSession) -> Bool {
        guard !userPausedGoal(session), CockpitClaudeGoalWaits.wait(for: session.id) == nil else { return false }
        switch session.provider {
        case .claude:
            return CockpitClaudeGoals.goal(for: session.id) != nil
        case .openCode:
            return CockpitNativeGoalObservation.openCodeGoal(for: session)?.status == "active"
        case .antigravity:
            return false
        default:
            if let goal = nativeGoalObservation(for: session)?.goal {
                return goal.state == .active
            }
            return (orchestration?.state.tasks ?? []).contains { task in
                !task.isArchived && task.source.kind == .nativeGoal && task.snapshot.status != .completed
                    && task.responsibleSession.map { OrchestrationCurrentSession.matches($0, session) } == true
            }
        }
    }

    /// A start, switch, migration or reopen in progress is movement, not a stall.
    private func stallGuardInFlight(_ id: SessionID) -> Bool {
        CockpitClaudeMigration.inFlight.contains(id) || CockpitRuntimeSwitchTransactions.held.contains(id)
            || CockpitRestoreInFlight.sessions.contains(id) || CockpitSessionReopenControl.openingTargets[id] != nil
            || CockpitClaudeContinuations.running[id] != nil
    }

    /// Claude's transcript time is its activity; other tiles the watchdog's own observation of their view.
    func stallGuardLastActivity(_ session: WorkspaceSession) async -> Date? {
        let queued = CockpitWorkerLinks.shared.queuedInputs[session.id]?.isEmpty == false
        // A wake notes a use, so for a lead that proves nothing. No loop: an episode is woken once, then reported.
        let isLead = (orchestration?.state.settings.projectLeads ?? []).contains { $0.sessionID == session.id }
        var dates = [
            runtimeStore.runtime(for: session.id)?.lifecycle.lastUserKeystroke,
            CockpitProvenDeliveries.lastDelivery(to: session.id, queued: queued),
            isLead ? nil : CockpitResourceComposition.shared.lastUse[session.id], session.lastActivityAt,
        ]
        if !session.isClaudeSession {
            dates.append(CockpitStallGuardActivity.lastChange(session.id))
        }
        if session.isClaudeSession, let conversation = session.threadID.flatMap(UUID.init(uuidString:)) {
            let directory = URL(fileURLWithPath: session.path)
            let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
            await dates.append(Task.detached(priority: .utility) {
                try? ClaudeTranscriptStore.transcriptURL(
                    sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                ).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.value)
        }
        return dates.compactMap(\.self).max()
    }

    /// A stop the watchdog must not lift: STOP of a scope or the user's own process stop since the last work.
    private func stallGuardStop(_ session: WorkspaceSession, running: Bool, lastActivity: Date?) -> String? {
        if scopeStopped(session) {
            return String(localized: "Die Kachel ist gestoppt (Bereichs- oder Nutzerstopp).", bundle: .main)
        }
        if !running, let stopped = CockpitLimitedClaudeGoalResume.userStoppedAt(session.id),
           stopped >= lastActivity ?? .distantPast {
            return String(localized: "Der Nutzer hat den Prozess beendet.", bundle: .main)
        }
        return nil
    }

    /// 0 %, refused credit or per-use billing: no automatic work goes there (TC#117).
    func stallGuardAccountEmpty(_ account: AccountID, session: SessionID?) -> String? {
        if accountBillsPerUse(account) {
            return String(
                localized: "Das Konto rechnet pro Nutzung ab; dort setzt nichts automatisch fort.", bundle: .main,
            )
        }
        if session.map({ ClaudeActivityMonitor.shared.creditRefused.contains($0) }) == true
            || accountOutOfCredit(account) != nil {
            return String(localized: "Das Konto hat kein Guthaben (402).", bundle: .main)
        }
        guard limitSwitchQuotaVerdict(account) == .exhausted else { return nil }
        return CockpitStallGuard.quotaExhausted
    }

    /// The user's unsent text owns the tile; the user writes, not the watchdog.
    func stallGuardOwner(_ session: WorkspaceSession) -> String? {
        guard ClaudeUnsentMessages.pending[session.id] != nil || CockpitTypingLock.isHeld(session.id)
            || CockpitChatDraftStore.hasDraft(session: session.id, account: session.accountID) else { return nil }
        return String(localized: "Ein Entwurf des Nutzers wartet in der Kachel.", bundle: .main)
    }

    /// A goal whose checks Claude capped waits for the user. What the limited-goal resume takes (TC#117) is
    /// that path's, which has not solved it within the hour: a limit stop, or a process that ended mid-goal.
    /// A running tile with an open goal only counts for it when held by its limit.
    private func stallGuardClaudeOwner(
        _ session: WorkspaceSession, turn: ClaudeTranscript, running: Bool,
    ) -> String? {
        if turn.isGoalCheckCapped {
            return String(
                localized: "Claude hat die Zielprüfungen ausgeschöpft; das Ziel wartet auf den Nutzer.",
                bundle: .main,
            )
        }
        let limited = CockpitLimitedClaudeGoalResume.facts(of: turn)
        guard limited.heldByLimit || (limited.endedMidGoal && !running), limitedGoalCandidate(session)
        else { return nil }
        return String(
            localized: "Die Fortsetzung nach dem Kontolimit ist zuständig und hat es noch nicht gelöst.",
            bundle: .main,
        )
    }

    private func stallGuardClaudeTurn(_ session: WorkspaceSession) async -> ClaudeTranscript? {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else { return nil }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        return await Task.detached(priority: .utility) {
            ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                tailBytes: 300_000,
            )
        }.value
    }
}
