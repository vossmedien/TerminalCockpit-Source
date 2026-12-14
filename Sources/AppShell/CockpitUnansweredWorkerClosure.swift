import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import ReleaseChannelFeature

extension CockpitRootView {
    /// Lead workers the accepted path left open (`CockpitUnansweredWorkers`). Runs after
    /// `closeFinishedWorkerTiles`, so an accepted worker still closes with its own contract and retirement.
    /// Ceiling: `sessionStatus(for:)` per open worker tile; fine for tens of tiles, cache statuses per pass
    /// if hundreds stay open.
    func closeUnansweredWorkerTiles(now: Date = Date()) async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              !CockpitGlobalStopPolicy.shared.isStopped else { return }
        let links = CockpitWorkerLinks.shared.links
        let open = workspaceSessions.filter { links[$0.id] != nil && workspaceTiles.isVisible($0.id) }
        CockpitGitWorkspace.watch(open.map(\.path), for: "unanswered-workers")
        CockpitWorkerRetention.dirtyWorktrees.retain(Set(open.compactMap { links[$0.id]?.delegationID }))
        CockpitWorkerRestStarts.shared.retain(Set(open.compactMap { links[$0.id]?.delegationID }))
        let inbox = DelegationInbox.standard
        let pending = await Task.detached(priority: .utility) { inbox.pendingReportDelegationIDs() }.value
        for session in workspaceSessions where links[session.id] != nil {
            // A reported worker without worktree has its own rule (`closeWorkerTilesWithoutWorktree`); every
            // reported worker passed by names the rule that decides instead (TC#183).
            guard let link = CockpitWorkerLinks.shared.links[session.id],
                  CockpitWorkerRetention.judges(unansweredWorkerSkip(session, link: link), link.delegationID)
            else { continue }
            do {
                try await closeUnansweredWorker(session, link: link, pendingReports: pending, now: now)
            } catch {
                CockpitWorkerRetention.note(link.delegationID, "Schließen unbestätigt: \(error.localizedDescription)")
            }
        }
    }

    private func closeUnansweredWorker(
        _ session: WorkspaceSession, link: WorkerLink, pendingReports: Set<String>, now: Date,
    ) async throws {
        let delay = (orchestration?.state.settings ?? .init()).workerCloseDelay
        var facts = try await unansweredWorkerFacts(session, link: link, pendingReports: pendingReports)
        // Git only once everything else would let the tile go.
        facts.worktreeClean = true
        var verdict = CockpitUnansweredWorkers.verdict(facts, delay: delay, now: now)
        if !verdict.keeps {
            // A removed worktree can hold no uncommitted work; only an unreadable one proves nothing.
            facts.worktreeClean = CockpitRemovedWorktrees.removed.contains(session.id) ? true
                : await unansweredWorktreeIsClean(session, link: link, now: now)
            verdict = CockpitUnansweredWorkers.verdict(facts, delay: delay, now: now)
        }
        try await applyUnansweredVerdict(verdict, session: session, link: link)
    }

    /// A dirty worktree stays dirty without Git until it or its repository changes: build 1898 ran a full
    /// `git status` every 10 s for each such worker.
    private func unansweredWorktreeIsClean(_ session: WorkspaceSession, link: WorkerLink, now: Date) async -> Bool? {
        let stamp = CockpitGitWorkspace.stamp(of: session.path), id = link.delegationID
        if CockpitWorkerRetention.dirtyWorktrees.answer(for: id, stamp: stamp, now: now) != nil {
            return false
        }
        let checkout = try? await GitWorkspaceService(executor: CockpitGitWorkspace.executor)
            .inspect(URL(fileURLWithPath: session.path))
        let clean = CockpitUnansweredWorkers.workerCheckoutIsClean(
            checkout, link: link, inMainCheckout: CockpitWorkerPlacements.inMainCheckout(link.delegationID),
        )
        if clean == false {
            CockpitWorkerRetention.dirtyWorktrees.record(true, for: id, stamp: stamp, at: now)
        } else {
            CockpitWorkerRetention.dirtyWorktrees.forget(id)
        }
        return clean
    }

    private func applyUnansweredVerdict(
        _ verdict: CockpitUnansweredWorkers.Verdict, session: WorkspaceSession, link: WorkerLink,
    ) async throws {
        switch verdict {
        case let .keep(reason):
            CockpitWorkerRetention.note(link.delegationID, reason)
        case let .persistReport(outcome):
            // The normal report path delivers it to the lead and marks the link reported; the close follows.
            let inbox = DelegationInbox.standard, id = link.delegationID
            let exists = await Task.detached(priority: .utility) {
                CockpitDelegationTerminalOutcome.hasOriginalReport(id, in: inbox)
            }.value
            guard !exists, CockpitWorkerLinks.shared.links[session.id] == link else { return }
            try inbox.submit(CockpitUnansweredWorkers.persistedReport(
                delegationID: id, outcome: outcome, path: Self.place(of: link),
            ))
            CockpitWorkerRetention.note(id, "Bericht ohne Lead-Entscheidung gesichert; Zustellung an den Lead läuft")
        case let .close(reason):
            try await closeUnansweredWorkerTile(session, link: link, reason: reason)
        }
    }

    private func closeUnansweredWorkerTile(_ session: WorkspaceSession, link: WorkerLink, reason: String) async throws {
        var closed = false
        var key: String?
        try await CockpitTypingLock.tryRunToClose(session.id) {
            guard unansweredWorkerMayClose(session, link: link) else { return }
            // A live Codex original is read again: a failed read never means idle.
            if !session.isClaudeSession, !session.isOpenCodeSession,
               runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
                guard try await verifiedSessionIdle(session), unansweredWorkerMayClose(session, link: link)
                else { return }
            }
            // Read before closing: the PTY host key (`started <key>`) the tile check matches by.
            key = runtimeStore.runtime(for: session.id)?.lifecycle.persistenceKey
            // The completion keeps the report's summary (from the delegation receipt) and this reason.
            try await closeSessionTile(session, automatic: true, reason: reason, stillAllowed: {
                unansweredWorkerMayClose(session, link: link)
            })
            closed = true
        }
        guard closed else {
            let status = sessionStatus(for: session)
            let hold = unansweredWorkerGuard(session, status: status, holdingTypingLock: false)
            return CockpitWorkerRetention.note(link.delegationID, hold ?? "Eingabe läuft oder Stopp aktiv")
        }
        // Same tail as the restart lines (`key <key>`, "-" without a host key).
        let detail = "\(reason) key \(key ?? "-")"
        CockpitOrchestrationLog.logger.notice(
            "closed unanswered worker \(link.delegationID, privacy: .public): \(detail, privacy: .public)",
        )
    }

    /// Rechecked inside the typing lock and after the completion record was saved.
    private func unansweredWorkerMayClose(_ session: WorkspaceSession, link: WorkerLink) -> Bool {
        let status = sessionStatus(for: session)
        return !CockpitGlobalStopPolicy.shared.isStopped && CockpitWorkerLinks.shared.links[session.id] == link
            && workspaceTiles.isVisible(session.id)
            && CockpitUnansweredWorkers.settles(status, processRunning: workerProcessMayRun(session.id))
            && unansweredWorkerGuard(session, status: status, holdingTypingLock: true) == nil
    }

    /// A worker is reported cancelled only once its end is proven: a tile this run has not attached
    /// may run on in the PTY host, and an unread or unreadable host proves nothing (TC#66).
    func workerProcessMayRun(_ session: SessionID) -> Bool {
        runtimeStore.runtime(for: session)?.lifecycle.isRunning == true
            || CockpitWriterClaimObservation.hostServes(session)
    }

    private func unansweredWorkerFacts(
        _ session: WorkspaceSession, link: WorkerLink, pendingReports: Set<String>,
    ) async throws -> CockpitUnansweredWorkers.Facts {
        let status = sessionStatus(for: session)
        let since = CockpitWorkerRestStarts.shared.observe(link.delegationID, status: status)
        var facts = CockpitUnansweredWorkers.Facts(
            reported: link.reported, outcome: link.outcome, reportedAt: link.reportedAt, restingSince: since,
            status: status, processRunning: workerProcessMayRun(session.id), lastInput: lastWorkerInput(session.id),
            guardReason: unansweredWorkerGuard(session, status: status, holdingTypingLock: false),
            accepted: releasedWorkerAccepted(session, link: link),
        )
        // Cheap facts first: a working or guarded tile needs no goal, inbox or journal read.
        guard CockpitUnansweredWorkers.settles(status, processRunning: facts.processRunning), facts.guardReason == nil
        else { return facts }
        facts.goal = await retiringWorkerGoal(session)?.state
        let (inbox, id) = (DelegationInbox.standard, link.delegationID)
        let receipt = await Task.detached(priority: .utility) { inbox.sessionReceipt(id: id) }.value
        let handback = CockpitLeadHandbackObservation.receipts.last { $0.delegationID == id }
        facts.changesRequested = handback?.decision?.outcome == .changesRequested
            || receipt?.cost?.leadDecision == "changesRequested"
        // What a report on its way waits for is the kept reason, not "Bericht wird zugestellt" for good.
        let flight = CockpitWorkerReportWaits.flight(
            pendingFile: pendingReports.contains(id), receiptReported: receipt?.report != nil,
            wait: link.reported ? nil : CockpitWorkerReportWaits.reason(for: id),
        )
        facts.reportInFlight = flight.inFlight
        facts.guardReason = flight.reason
        if link.reported {
            facts.delivery = pendingReports.contains(id) ? .pending : try await workerReportDelivery(link)
            facts.delivery = CockpitUnansweredWorkers.delivery(
                facts.delivery, packaged: handback != nil,
                hasLead: orchestration?.projectLeadPresence(for: session.projectID),
                leadReachable: projectLeadIsReachable(session.projectID),
            )
        }
        return facts
    }

    /// The lead's report record in the durable journal: delivered once one reached its native turn,
    /// pending while one still waits, is sent or uncertain (`CockpitUnansweredWorkers.delivery`).
    private func workerReportDelivery(_ link: WorkerLink) async throws -> CockpitUnansweredWorkers.Delivery {
        let handoff = "worker-handoff:" + link.delegationID
        let recorded = CockpitLeadHandbackObservation.receipts.filter { $0.delegationID == link.delegationID }
            .map { "worker-report:" + $0.reportFile }
        let projected = NativeInstructionJournal.shared.records.values.filter {
            $0.receipt.authorizationScope == "worker-report"
                && (try? Self.workerReportHandoff($0.receipt.authorizationID)) == handoff
        }.map(\.receipt.intentID)
        var phases: [NativeInstructionReceipt.Phase] = []
        for intent in Set(recorded + projected).sorted() {
            if let record = try await NativeInstructionJournal.shared.lookup(intent),
               record.receipt.authorizationScope == "worker-report" {
                phases.append(record.receipt.phase)
            }
        }
        return CockpitUnansweredWorkers.delivery(phases)
    }

    /// The first live reason a resting worker stays; nil when none.
    private func unansweredWorkerGuard(
        _ session: WorkspaceSession, status: SessionStatus, holdingTypingLock: Bool,
    ) -> String? {
        let id = session.id
        if tileHoldsUserFocus(id) {
            return "Kachel ist ausgewählt oder fokussiert"
        }
        if waitsForUser(id) || CockpitWorkerLinks.shared.approvals.contains(where: { $0.requester == id }) {
            return "offene Frage oder Freigabe"
        }
        if let hold = workerInputHold(id) {
            return hold
        }
        // The scope stop is the state this rule closes; the global stop is checked by every caller.
        if !CockpitFinishedWorkerClosure.permitsProtectedInput(
            session, stopped: false, scopeStopped: false, userPaused: userPausedGoal(session),
            queuedInputs: CockpitWorkerLinks.shared.queuedInputs[id],
            receipts: NativeInstructionJournal.shared.records.values.map(\.receipt),
        ) || CockpitSessionInputs.isDeliveringGoal(id) {
            return "Eingabe oder Zustellung an den Worker offen"
        }
        if !holdingTypingLock, CockpitTypingLock.isHeld(id) {
            return "Eingabe läuft"
        }
        if CockpitFinishedWorkerClosure.hasOpenChildren(id, links: CockpitWorkerLinks.shared.links) {
            return "eigene Worker sind noch offen"
        }
        if isReopenedWorkerProtected(session, link: CockpitWorkerLinks.shared.links[id]) {
            return "vom Nutzer wieder geöffnet"
        }
        return CockpitUnansweredWorkers.busyHold(status)
    }
}

extension CockpitUnansweredWorkers {
    /// A project without a lead can confirm nothing. A stopped or closed lead confirms as little, but only
    /// its waiting package still reaches it; without one the rejected text was the only copy, so the tile
    /// keeps pointing at it. `hasLead` nil is unknown and read as neither.
    static func delivery(_ delivery: Delivery, packaged: Bool, hasLead: Bool?, leadReachable: Bool) -> Delivery {
        guard delivery == .unproven, let hasLead else { return delivery }
        return !hasLead || (packaged && !leadReachable) ? .notApplicable : delivery
    }

    /// Unresolved records never leave the journal's projection (they are recovered at launch), and a link
    /// is marked reported only after its report record was confirmed. So no record at all means it was
    /// resolved and aged out of the projection; a rejected or failed one alone proves nothing.
    static func delivery(_ phases: [NativeInstructionReceipt.Phase]) -> Delivery {
        if phases.contains(where: { [.waiting, .sending, .submitted, .unknown].contains($0) }) {
            return .pending
        }
        if phases.isEmpty {
            return .delivered
        }
        return phases.contains { [.accepted, .resultSubmitted, .verified].contains($0) } ? .delivered : .unproven
    }

    /// A worker placed in the main checkout in this app run (#104) answers only for its own files there;
    /// any other one, and one without named files, answers for the whole checkout.
    static func workerCheckoutIsClean(
        _ checkout: GitCheckoutSnapshot?, link: WorkerLink, inMainCheckout: Bool,
    ) -> Bool? {
        guard let checkout else { return nil }
        guard inMainCheckout, link.worktree == nil, let owned = link.contract?.ownedFiles, !owned.isEmpty,
              let changed = try? GitWorkspaceParsing.statusPaths(checkout.status) else { return checkout.isClean }
        return DelegationContract.overlapping(owned, changed).isEmpty
    }
}
