import CockpitInboxFeature
import CodexRuntime
import CoreDomain
import Foundation
import ProjectFeature

/// Frees file claims of workers that provably stopped writing. A link counted as writing until the
/// lead acknowledged its report, so a worker that already reported (or one whose process died) held
/// its files for hours (lease 9a5bab95). A running or sleeping worker of an unfinished delegation and
/// a worker in a requested correction always keep their claim. A durable launch record outlives the
/// delegation receipt that released it (archived or pruned files, 8fcc4270): its bound start without
/// live process or sleep record, its unstarted `unknown` start without tile or any binding, or its
/// reported link without process, frees the files too.
enum WriterClaimRelease {
    /// A process seen absent this long frees the files. Ceiling: the first sighting is in memory, so an
    /// app restart starts the wait again; a persisted exit time would remove that delay.
    static let processGoneGrace: TimeInterval = 15 * 60
    /// A writer claim without `owned_files` blocks the entire project; without a fresh commit or
    /// session activity for this long it expires so disjoint delegations can proceed (TC#334).
    static let unboundedClaimTimeout: TimeInterval = 30 * 60

    /// `workerPresent`: a tile, live process or sleep record; `workerProcess`: a live process or sleep record.
    static func launchFacts(
        _ receipt: NativeInstructionReceipt, workerPresent: Bool, correctionPending: Bool,
        workerProcess: Bool = true, linkReported: Bool = false, stopped: Bool = false,
        inbox: DelegationInbox = .standard,
    ) -> WriterClaimFacts {
        let id = String(receipt.intentID.dropFirst("worker-handoff:".count))
        // App-internal observation of both receipt families, not authority to act as their caller.
        let delegation = inbox.externalReceipt(id: id)
        // Only an ended, unbound start: planned/queued launches and any observed binding stay protected.
        // A host wait queues only a `launching` start of this app run; once `unknown`, an archived or
        // pruned receipt leaves nothing that could still start it (6a8ae434).
        let unstarted = delegation.map {
            $0.state == .unknown && $0.hostWait == nil && $0.sessionID == nil && $0.threadID == nil
        } ?? true
        let tileless = receipt.launchState == .unknown && receipt.phase == .waiting && unstarted
            && receipt.target.threadID == nil && receipt.target.runtimeRevision == nil
            && receipt.observedThreadID == nil && receipt.observedRuntimeRevision == nil
            && receipt.nativeTurnID == nil && !workerPresent
        // A bound start had its process. Nothing of it left: it ended at the latest at its last receipt
        // update. A closed tile alone writes nothing; reopening it starts a process again (81869523).
        let vanished = receipt.launchState == .bound && !workerProcess
        return WriterClaimFacts(
            delegationState: delegation?.state, hasReport: delegation?.report != nil,
            correctionPending: correctionPending, processRunning: !tileless && !vanished && workerProcess,
            linkReported: linkReported, stopped: stopped, stopReport: isStopReport(delegation?.report),
            goneSince: tileless ? receipt.queuedAt : vanished ? receipt.updatedAt : nil,
        )
    }

    static func reason(_ facts: WriterClaimFacts, now: Date) -> String? {
        guard !facts.correctionPending else { return nil }
        if facts.delegationState == .reported {
            // A stop's end report frees the files only while the worker rests stopped.
            return facts.hasReport && !runsAgainAfterStop(facts) ? "Delegation gemeldet" : nil
        }
        if facts.delegationState == .declined {
            return "Delegation verworfen"
        }
        if facts.delegationState == .failedStart, !facts.processRunning, !facts.sleeping {
            return "Delegation nicht gestartet"
        }
        if facts.delegationState == .ended, !facts.processRunning, !facts.sleeping {
            return "Delegation beendet"
        }
        if facts.linkReported, !facts.processRunning, !facts.sleeping {
            return "Worker gemeldet, kein Workerprozess"
        }
        guard !facts.processRunning, !facts.sleeping, let since = facts.goneSince,
              now.timeIntervalSince(since) >= processGoneGrace else { return nil }
        return "Workerprozess seit \(Int(now.timeIntervalSince(since) / 60)) min beendet"
    }

    /// TC#334: releases a writer claim that declares no `owned_files` once `unboundedClaimTimeout`
    /// (30 min) has elapsed without a fresh commit or session activity. Bounded claims are untouched.
    static func unboundedClaimReason(
        ownedFiles: [String], startedAt: Date, lastActivityAt: Date? = nil, lastCommitAt: Date? = nil,
        now: Date,
    ) -> String? {
        guard ownedFiles.isEmpty else { return nil }
        let latest = [startedAt, lastActivityAt, lastCommitAt].compactMap(\.self).max() ?? startedAt
        let elapsed = now.timeIntervalSince(latest)
        guard elapsed >= unboundedClaimTimeout else { return nil }
        return "Claim ohne Dateiliste seit \(Int(elapsed / 60)) min ohne Commit/Aktivität abgelaufen"
    }

    /// Reads the latest commit timestamp of a Git worktree from its `.git` metadata.
    static func lastCommitDate(inWorktree path: String?) -> Date? {
        GitWorktrees.lastCommitDate(inWorktree: path)
    }
}

extension CockpitRootView {
    /// The writers admission checks against, without claims of workers that ended. A worker whose
    /// stop wrote its end report and that runs again claims its files even once that report was taken.
    func liveWriterClaims(
        in project: ProjectID, now: Date = Date(), inbox: DelegationInbox = .standard,
        latch: CockpitScopeStopLatch = .shared,
    ) -> [WorkerAdmission.Running] {
        let open = openTileSessionIDs
        let live = CockpitWorkerLinks.shared.runningWriters(
            in: project, openTiles: open, currentSessions: allWorkspaceSessions,
        ) { session, link in
            let files = link.contract?.ownedFiles ?? []
            let facts = writerClaimFacts(session, delegation: link.delegationID, now: now, inbox: inbox, latch: latch)
            let reason = WriterClaimRelease.reason(facts, now: now) ?? unboundedClaimReleaseReason(
                delegationID: link.delegationID, ownedFiles: files, startedAt: link.startedAt,
                session: session, worktree: link.worktree, now: now,
            )
            guard let reason else { return false }
            noteReleasedWriterClaim(link.delegationID, files: files, reason: reason)
            return true
        }
        let reopened = reopenedLiveWriterClaims(
            in: project, open: open, excluding: Set(live.map(\.delegationID)), now: now, inbox: inbox, latch: latch,
        )
        let external = filteredExternalWriterClaims(in: project, open: open, now: now, inbox: inbox, latch: latch)
        return live + reopened + external
    }

    private func reopenedLiveWriterClaims(
        in project: ProjectID, open: Set<SessionID>, excluding liveIDs: Set<String>,
        now: Date, inbox: DelegationInbox, latch: CockpitScopeStopLatch,
    ) -> [WorkerAdmission.Running] {
        CockpitWorkerLinks.shared.links.compactMap { session, link -> WorkerAdmission.Running? in
            guard link.reported, link.projectID == project, open.contains(session),
                  !liveIDs.contains(link.delegationID),
                  WriterClaimRelease.runsAgainAfterStop(
                      writerClaimFacts(session, delegation: link.delegationID, now: now, inbox: inbox, latch: latch),
                  ) else { return nil }
            let files = link.contract?.ownedFiles ?? []
            if let reason = unboundedClaimReleaseReason(
                delegationID: link.delegationID, ownedFiles: files, startedAt: link.reportedAt ?? link.startedAt,
                session: session, worktree: link.worktree, now: now,
            ) {
                noteReleasedWriterClaim(link.delegationID, files: files, reason: reason)
                return nil
            }
            return .init(delegationID: link.delegationID, ownedFiles: files, parent: link.parent)
        }
    }

    private func filteredExternalWriterClaims(
        in project: ProjectID, open: Set<SessionID>, now: Date, inbox: DelegationInbox, latch: CockpitScopeStopLatch,
    ) -> [WorkerAdmission.Running] {
        externalLiveWriterClaims(in: project, open: open, now: now, inbox: inbox, latch: latch).filter { claim in
            guard claim.ownedFiles.isEmpty,
                  let match = CockpitWorkerLinks.shared.externalLinks.first(where: {
                      $0.value.delegationID == claim.delegationID && $0.value.projectID == project
                  }) else { return true }
            if let reason = unboundedClaimReleaseReason(
                delegationID: claim.delegationID, ownedFiles: claim.ownedFiles, startedAt: match.value.startedAt,
                session: match.key, worktree: match.value.worktree, now: now,
            ) {
                noteReleasedWriterClaim(claim.delegationID, files: [], reason: reason)
                return false
            }
            return true
        }
    }

    /// A launch claim (`worker-handoff:<id>`) whose delegation already reported or was declined, or
    /// whose start never produced a tile within the grace period (timed-out or cancelled starts), or
    /// whose unbounded claim (`owned_files` empty) expired after 30 minutes without commit/activity.
    func launchClaimEnded(
        _ intentID: String, now: Date = Date(), inbox: DelegationInbox = .standard,
        records: [String: NativeInstructionRecord]? = nil,
    ) -> Bool {
        let store = records ?? NativeInstructionJournal.shared.records
        guard intentID.hasPrefix("worker-handoff:"),
              let record = store[intentID] else { return false }
        let receipt = record.receipt
        let id = String(intentID.dropFirst("worker-handoff:".count))
        let session = receipt.target.sessionID
        let ownedFiles = record.workDraft?.writeBoundaries ?? receipt.launchPlan?.ownedFiles ?? []
        let resources = CockpitResourceComposition.shared
        // A lost worker the recovery still starts again under its planned tile keeps its files.
        let held = resources.sleeps[session] != nil || resources.unreadableSleepIDs.contains(session)
            || awaitsWorkerRelaunch(session) || awaitsUnlinkedRelaunch(receipt, delegation: id)
        let process = writerProcessRunning(session, account: receipt.target.accountID) || held
        let live = held || launchSessionKnown(receipt, delegation: id)
        if let reason = WriterClaimRelease.orphanReason(receipt, sessionLive: live, inbox: inbox, now: now) {
            noteReleasedWriterClaim(id, files: ownedFiles, reason: reason)
            return true
        }
        let link = CockpitWorkerLinks.shared.links[session]
        let facts = WriterClaimRelease.launchFacts(
            receipt, workerPresent: process || allWorkspaceSessions.contains { $0.id == session },
            correctionPending: Self.correctionPending(id), workerProcess: process,
            linkReported: link?.delegationID == id && link?.reported == true,
            // A closed tile cannot run again after its stop; a reopen brings the tile back first.
            stopped: allWorkspaceSessions.first { $0.id == session }.map { restsStopped($0) } ?? true,
            inbox: inbox,
        )
        let startedAt = max(receipt.queuedAt, max(receipt.launchBeganAt ?? .distantPast, receipt.updatedAt))
        let worktree = receipt.launchPlan.flatMap { $0.branch == nil ? nil : $0.workingDirectory }
            ?? CockpitWorkerLinks.shared.externalLinks[session]?.worktree
            ?? link?.worktree
        let reason = WriterClaimRelease.reason(facts, now: now)
            ?? unboundedClaimReleaseReason(
                delegationID: id, ownedFiles: ownedFiles, startedAt: startedAt, session: session,
                worktree: worktree, now: now,
            )
        guard let reason else { return false }
        noteReleasedWriterClaim(id, files: ownedFiles, reason: reason)
        return true
    }

    private func unboundedClaimReleaseReason(
        delegationID: String, ownedFiles: [String], startedAt: Date, session: SessionID,
        worktree: String?, now: Date,
    ) -> String? {
        guard ownedFiles.isEmpty, !Self.correctionPending(delegationID) else { return nil }
        let lastActivityAt = allWorkspaceSessions.first { $0.id == session }?.lastActivityAt
        // Short-circuit before touching the worktree's `.git` metadata while startedAt/activity is fresh.
        guard WriterClaimRelease.unboundedClaimReason(
            ownedFiles: ownedFiles, startedAt: startedAt, lastActivityAt: lastActivityAt, now: now,
        ) != nil else { return nil }
        let lastCommitAt = WriterClaimRelease.lastCommitDate(inWorktree: worktree)
        return WriterClaimRelease.unboundedClaimReason(
            ownedFiles: ownedFiles, startedAt: startedAt, lastActivityAt: lastActivityAt,
            lastCommitAt: lastCommitAt, now: now,
        )
    }

    /// Its tile, runtime or possible process, or a link or worker record of the delegation (moved tiles).
    private func launchSessionKnown(_ receipt: NativeInstructionReceipt, delegation: String) -> Bool {
        let session = receipt.target.sessionID
        return allWorkspaceSessions.contains { $0.id == session } || runtimeStore.runtime(for: session) != nil
            || CockpitWriterClaimObservation.processMayRun(session, account: receipt.target.accountID)
            || CockpitWorkerLinks.shared.worker(for: delegation) != nil
            || CockpitOrchestratorWorkers.all()[delegation] != nil
    }

    func writerClaimFacts( // also the external board-started writers' facts (TC#303)
        _ session: SessionID, delegation: String, now: Date, inbox: DelegationInbox, latch: CockpitScopeStopLatch,
    ) -> WriterClaimFacts {
        let receipt = inbox.externalReceipt(id: delegation)
        let tile = allWorkspaceSessions.first { $0.id == session }
        let running = writerProcessRunning(session, account: tile?.accountID)
        if running {
            CockpitWriterClaimObservation.goneSince[session] = nil
        } else if CockpitWriterClaimObservation.goneSince[session] == nil {
            CockpitWriterClaimObservation.goneSince[session] = now
        }
        let resources = CockpitResourceComposition.shared
        return WriterClaimFacts(
            delegationState: receipt?.state, hasReport: receipt?.report != nil,
            correctionPending: Self.correctionPending(delegation),
            processRunning: running,
            sleeping: resources.sleeps[session] != nil || resources.unreadableSleepIDs.contains(session),
            stopped: tile.map { restsStopped($0, latch: latch) } ?? false,
            stopReport: WriterClaimRelease.isStopReport(receipt?.report),
            goneSince: CockpitWriterClaimObservation.goneSince[session],
        )
    }

    /// Until its recovery attempt is over (`finished`), not merely begun (`attempted`).
    func awaitsUnlinkedRelaunch(_ receipt: NativeInstructionReceipt, delegation: String) -> Bool {
        !CockpitWorkerRecovery.finished.contains(delegation) && CockpitWorkerRecovery.isLostUnlinked(
            receipt, sessions: Set(allWorkspaceSessions.map(\.id)), remembered: CockpitRunningSessionMemory.load(),
        )
    }

    /// A started runtime counts as running; one exited, failed (a stop that timed out ends `.failed`
    /// with its process alive) or not started (a tile not yet attached after a restart) only while its
    /// process lives or the terminal host still serves it. A frontend gone still leaves a retained
    /// session backend that may write until its absence is proven.
    func writerProcessRunning(_ session: SessionID, account: AccountID?) -> Bool {
        let lifecycle = runtimeStore.runtime(for: session)?.lifecycle
        let frontend = switch lifecycle?.state {
        case .running, .starting, .stopping: true
        case .exited, .failed, .idle, nil:
            lifecycle?.isRunning == true || CockpitWriterClaimObservation.hostServes(session)
        }
        return frontend || CockpitWriterClaimObservation.backendMayRun(session, account: account)
    }

    /// Unknown before the first handback pass after launch: then every reported worker counts as in correction.
    private static func correctionPending(_ delegationID: String) -> Bool {
        CockpitLeadHandbackObservation.snapshot == nil || CockpitLeadHandbackObservation.receipts.contains {
            $0.delegationID == delegationID && $0.decision?.outcome == .changesRequested
        }
    }

    private func noteReleasedWriterClaim(_ delegationID: String, files: [String], reason: String) {
        guard CockpitWriterClaimObservation.noted.insert(delegationID).inserted else { return }
        let list = files.isEmpty ? "ohne Dateiliste" : files.prefix(6).joined(separator: ", ")
        let text = "Dateiansprüche von Worker \(delegationID) freigegeben (\(reason)): \(list)."
        CockpitOrchestrationLog.logger.notice("\(text, privacy: .public)")
        Task { await orchestration?.noteInChat(text, visible: true) }
    }
}
