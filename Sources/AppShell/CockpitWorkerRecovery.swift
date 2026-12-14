import CoreDomain
import Foundation
import ProjectFeature

/// Delegations whose lost worker a relaunch pass is handling in this run. A delegation leaves the
/// set again on a failed attempt, so the next due pass can retry it; the unlinked pass uses it to
/// leave a delegation alone while its tile is being started.
@MainActor
enum CockpitWorkerRecovery {
    static var attempted = Set<String>()
    /// Delegations whose relaunch in this run is over, whether the worker started or not.
    static var finished = Set<String>()
    static let relaunchSlot = "lost-worker-relaunch"
    /// A relaunch can fail for a moment (account, worktree, project): it is retried with a backoff
    /// until `maxAttempts`, and only then does the worker count as ended.
    static let maxAttempts = 3
    static let retryInterval: TimeInterval = 5 * 60
    /// Failures and their next slot are remembered in memory only. After an app restart the count
    /// starts at zero and the third attempt in that run is again the last one; the link, the waiting
    /// inputs and the last reason stay durable, so a restart retries instead of ending a worker whose
    /// relaunch never happened.
    static var attempts: [String: Int] = [:]
    static var nextAttempt: [String: Date] = [:]

    static func isDue(_ delegation: String, now: Date = Date()) -> Bool {
        (nextAttempt[delegation] ?? .distantPast) <= now
    }

    static func noteRelaunchFailed(_ delegation: String, now: Date = Date()) {
        attempts[delegation] = (attempts[delegation] ?? 0) + 1
        nextAttempt[delegation] = now.addingTimeInterval(retryInterval)
        // The attempt is over: the delegation is no longer in flight, so the next due pass may start
        // the retry instead of finding it blocked in `attempted` forever.
        attempted.remove(delegation)
    }

    static func isExhausted(_ delegation: String) -> Bool {
        (attempts[delegation] ?? 0) >= maxAttempts
    }

    /// A worker to start again: running at shutdown, its tile gone, and its brief never delivered
    /// or its planned launch known (`planned`), whose process the terminal host may still run.
    static func isLost(
        _ worker: SessionID, link: WorkerLink, sessions: Set<SessionID>, remembered: Set<UUID>, inputs: [String],
        planned: Bool = false,
    ) -> Bool {
        // Claude and OpenCode tiles keep their own conversation; a fresh start would lose the brief.
        !link.reported && WorkerProvider(link.provider).map { ![.claude, .opencode].contains($0) } == true
            && !sessions.contains(worker)
            && remembered.contains(worker.rawValue) && (!inputs.isEmpty || planned)
    }

    /// A lost worker whose start in a new tile is still to come, or under way, in this run: its
    /// waiting inputs, the user's instructions among them, go there with it (`move`). Until then its
    /// missing tile is no closed session, and an instruction waiting for it is not dropped.
    static func awaitsRelaunch(
        _ worker: SessionID, links: CockpitWorkerLinks, sessions: Set<SessionID>, remembered: Set<UUID>,
    ) -> Bool {
        guard let link = links.links[worker], !finished.contains(link.delegationID),
              !isExhausted(link.delegationID) else { return false }
        let inputs = links.inputs[worker] ?? []
        let planned = plannedLaunch(
            of: worker, delegation: link.delegationID,
            receipt: NativeInstructionJournal.shared.records["worker-handoff:" + link.delegationID]?.receipt,
        ) != nil
        return isLost(worker, link: link, sessions: sessions, remembered: remembered, inputs: inputs, planned: planned)
    }

    /// The planned launch of a lost worker. Started again under it, the tile keeps its ID: the
    /// terminal host hands back the process if it still runs, and a brief still waiting matches its
    /// target again; one already typed is never sent twice (the journal's phase decides). Without
    /// it a relaunch got an empty tile, or none for a worker whose thread did not exist yet when
    /// the app quit (AhoiBrowser a04fe40b and 10859456, 06.10.).
    static func plannedLaunch(
        of worker: SessionID, delegation: String, receipt: NativeInstructionReceipt?,
    ) -> NativeInstructionReceipt? {
        guard let receipt, receipt.intentID == "worker-handoff:" + delegation, receipt.launchPlan != nil,
              receipt.launchState == .bound, receipt.target.sessionID == worker,
              receipt.detail != NativeInstructionReceipt.retiredStaleDetail else { return nil }
        return receipt
    }
}

extension CockpitRootView {
    /// Workers that ended or went missing without a report: linked Codex ones start again, the
    /// orchestrator's own are announced in the chat.
    func followUpLostWorkers() async {
        await relaunchLostWorkers()
        await relaunchUnlinkedWorkers()
        await noticeEndedOrchestratorWorkers()
        bindOpenGlobalWorkerReceipts()
    }

    /// A Codex tile is saved once its thread exists, and Codex creates the thread with the first
    /// input. A worker still waiting for its brief was therefore gone after a restart and counted as
    /// cancelled (b822f861 and 6c8348b4 at "Update now", 29.09.). It starts again in its worktree,
    /// with its delegation and the inputs still waiting.
    private func relaunchLostWorkers() async {
        guard didBootstrapWorkspace, isPrimaryWindow else { return }
        // Each start awaits its worker's launch for minutes, which held the housekeeping slot in build
        // 1916 (TC#92). The pass runs in its own slot, one worker after another as before.
        CockpitQuestionLoop.runDetached(CockpitWorkerRecovery.relaunchSlot) {
            await relaunchLostWorkersPass(in: .shared)
        }
    }

    /// The pass itself, without the window and bootstrap gate that only a running app can satisfy.
    /// Each due lost worker gets one attempt per call; a failure records itself with a backoff, and
    /// the next pass after that slot tries again until `CockpitWorkerRecovery.maxAttempts`.
    func relaunchLostWorkersPass(in links: CockpitWorkerLinks = .shared, now: Date = Date()) async {
        let sessions = Set(allWorkspaceSessions.map(\.id))
        let remembered = CockpitRunningSessionMemory.load()
        for (worker, link) in links.links {
            let delegation = link.delegationID
            guard CockpitWorkerRecovery.awaitsRelaunch(
                worker, links: links, sessions: sessions, remembered: remembered,
            ), CockpitWorkerRecovery.isDue(delegation, now: now) else { continue }
            CockpitWorkerRecovery.attempted.insert(delegation)
            await relaunch(worker, link: link, now: now)
        }
    }

    func awaitsWorkerRelaunch(_ worker: SessionID) -> Bool {
        CockpitWorkerRecovery.awaitsRelaunch(
            worker, links: .shared, sessions: Set(allWorkspaceSessions.map(\.id)),
            remembered: CockpitRunningSessionMemory.load(),
        )
    }

    private func relaunch(_ worker: SessionID, link: WorkerLink, now: Date) async {
        let id = link.delegationID
        guard let project = link.projectID.flatMap({ id in projectController.projects.first { $0.id == id } }) else {
            CockpitOrchestrationLog.logger.notice("delegation \(id, privacy: .public) lost worker: project unknown")
            await noteRelaunchFailure(
                worker: worker, delegation: id, reason: String(localized: "Projekt unbekannt", bundle: .main),
                now: now,
            )
            return
        }
        let directory = link.worktree ?? project.canonicalPath
        guard await GitWorktrees.exists(directory) else {
            CockpitOrchestrationLog.logger.notice("delegation \(id, privacy: .public) lost worker: worktree gone")
            await noteRelaunchFailure(
                worker: worker, delegation: id, reason: String(localized: "Arbeitsordner fehlt", bundle: .main),
                now: now,
            )
            return
        }
        let planned = CockpitWorkerRecovery.plannedLaunch(
            of: worker, delegation: link.delegationID,
            receipt: NativeInstructionJournal.shared.records["worker-handoff:" + link.delegationID]?.receipt,
        )
        let plan = planned?.launchPlan
        do {
            let parent = allWorkspaceSessions.first { $0.id == link.parent }
            // Under the planned tile ID the terminal host hands back the Codex process if it still runs.
            let tile = try await launchWorker(
                WorkerProvider.requested(link.provider), project: project,
                directory: plan?.workingDirectory ?? directory,
                preferring: parent, model: plan?.model, reasoning: plan?.reasoningEffort,
                accountID: planned?.target.accountID, taskClass: link.taskClass,
                reservedSessionID: planned?.target.sessionID, placement: link.placement,
                requirements: CockpitRemoteWorkers.requirements(for: link.contract),
                permissions: plan?.permissions, spendingDelegation: id,
            )
            adoptRelaunch(worker: worker, tile: tile, delegation: id)
            CockpitWorkerRecovery.finished.insert(id)
        } catch {
            await noteRelaunchFailure(worker: worker, delegation: id, reason: error.localizedDescription, now: now)
        }
    }

    private func adoptRelaunch(worker: SessionID, tile: SessionID, delegation id: String) {
        if tile != worker {
            CockpitWorkerLinks.shared.move(worker, to: tile)
            CockpitSessionRoles.shared.set(CockpitSessionRoles.shared.role(for: worker), for: tile)
            CockpitRunningSessionMemory.record(previous: [worker.rawValue], current: [])
        }
        CockpitOrchestrationLog.logger.notice(
            "delegation \(id, privacy: .public) lost worker started again, same tile \(tile == worker)",
        )
    }

    private func noteRelaunchFailure(worker: SessionID, delegation: String, reason: String, now: Date) async {
        CockpitWorkerRecovery.noteRelaunchFailed(delegation, now: now)
        let exhausted = CockpitWorkerRecovery.isExhausted(delegation)
        // A refused relaunch is shown, not only logged: the tile's own status names it and the
        // orchestrator chat receives a visible line (review 6, point 5). A temporary failure keeps
        // the link and its waiting inputs; only the last attempt ends the worker.
        CockpitWorkerRetention.lastReason[delegation] = (exhausted
            ? "Neustart endgültig abgelehnt: " : "Neustart abgelehnt: ") + reason
        let limit = exhausted
            ? String(
                localized: "Der Worker gilt nach den erlaubten Versuchen als beendet.", bundle: .main,
            )
            : ""
        await orchestration?.noteWorkerReport(
            "Delegation \(delegation): Der verlorene Worker wurde nicht neu gestartet: \(reason)" + limit,
            sessionIDs: [worker], visible: true,
        )
        CockpitOrchestrationLog.logger
            .notice("delegation \(delegation, privacy: .public) lost worker not restarted: \(reason, privacy: .public)")
    }
}
