import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// A receipt's state must stay true on its own: nothing else revisits a start left behind by a
/// restart, a `started` whose tile closed, or a worker resting without its report. One pass over the
/// receipts, at most once a minute, off the intake slot.
@MainActor
enum CockpitDelegationStates {
    static let interval: TimeInterval = 60
    /// Tiles and their processes come back after bootstrap; nothing is called gone before that.
    static let restoreGrace: TimeInterval = 120
    static let leadWait: TimeInterval = 10 * 60
    /// The first sweep settles old receipts silently: nobody waits for most of them any more.
    static let sweepKey = "cockpit.delegations.started-sweep-v1"
    static var lastPass = Date.distantPast
    static var firstPass: Date?
    /// When each worker's current rest began; a restart only delays its follow-up.
    static var restingSince: [String: Date] = [:]
    /// The recovery gets its time, not forever: a relaunch that never comes must not hide a worker.
    static let relaunchWait: TimeInterval = 10 * 60
    static var relaunchWaits: [String: Date] = [:]
    nonisolated static let hiddenWorker = "Worker läuft möglicherweise noch, hat aber keine sichtbare Kachel und "
        + "nicht berichtet."

    static func isDue(now: Date) -> Bool {
        now.timeIntervalSince(lastPass) >= interval
    }

    static func sessionsRestored(now: Date) -> Bool {
        firstPass.map { now.timeIntervalSince($0) >= restoreGrace } ?? false
    }

    static func leadWaitOver(now: Date) -> Bool {
        firstPass.map { now.timeIntervalSince($0) >= leadWait } ?? false
    }

    /// `started` needs an open tile or a running process; a worker to come back keeps its receipt.
    nonisolated static func endsLostWorker(
        _ receipt: ExternalDelegationReceipt, pendingReports: Set<String>, sessionOpen: Bool, awaitsRelaunch: Bool,
    ) -> Bool {
        receipt.state == .started && receipt.mayStillReport && receipt.sessionID != nil
            && !pendingReports.contains(receipt.id) && !sessionOpen && !awaitsRelaunch
    }

    static func relaunchWaitOver(_ delegation: String, now: Date) -> Bool {
        let since = relaunchWaits[delegation] ?? now
        relaunchWaits[delegation] = since
        return now.timeIntervalSince(since) >= relaunchWait
    }

    enum HiddenNote: Equatable {
        case keep, show, clear
    }

    /// What may run without a tile shows up, and stops showing once its tile is back.
    nonisolated static func hiddenNote(
        _ receipt: ExternalDelegationReceipt, tileVisible: Bool, now: Date,
    ) -> HiddenNote {
        if tileVisible {
            return receipt.attention == hiddenWorker ? .clear : .keep
        }
        let due = now.timeIntervalSince(receipt.updatedAt) >= ExternalDelegationReceipt.stallAge
        return receipt.attention == nil && due ? .show : .keep
    }

    nonisolated static func endedReason(session: String, place: String) -> String {
        "Session \(session.prefix(6).uppercased()) ist nicht mehr offen und hat nicht berichtet; ihr Stand liegt in "
            + "\(place). Nicht blind neu senden, erst den Stand prüfen."
    }
}

extension CockpitRootView {
    func runDelegationStateReconciliation(inbox: DelegationInbox) async {
        let now = Date()
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              !workspaceSessions.isEmpty, CockpitDelegationStates.isDue(now: now) else { return }
        CockpitDelegationStates.lastPass = now
        CockpitDelegationStates.firstPass = CockpitDelegationStates.firstPass ?? now
        let (receipts, pending, retained) = await Task.detached(priority: .utility) {
            (inbox.recentReceipts(limit: .max), inbox.pendingReportDelegationIDs(), inbox.approvedStartIDs())
        }.value
        await resolveApprovedStarts(receipts, retained: retained, in: inbox, now: now)
        await releaseWithdrawnDelegations(receipts, in: inbox) // #348
        guard CockpitDelegationStates.sessionsRestored(now: now) else { return }
        await reconcileStartedWorkers(receipts, pendingReports: pending, in: inbox)
        guard !CockpitGlobalStopPolicy.shared.isStopped else { return }
        expireForwardedDelegations(receipts, in: inbox, now: now)
        await followUpRestingWorkers(receipts, pendingReports: pending, in: inbox, now: now)
    }

    /// A worker started again in a new tile keeps its link, not the session on its receipt.
    func workerID(of receipt: ExternalDelegationReceipt) -> SessionID? {
        CockpitWorkerLinks.shared.worker(for: receipt.id)
            ?? receipt.sessionID.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:))
    }

    /// A tile in use; one the Cockpit's own stop holds for hours is not (TC#117).
    private func workerSessionIsOpen(_ worker: SessionID) -> Bool {
        delegationWorkerTileOpen(worker) || runtimeStore.runtime(for: worker)?.lifecycle.isRunning == true
    }

    /// What may still write keeps its receipt, a backend that outlived its tile too: only a proven
    /// absence ends it. Unread state counts as running and is read again next pass.
    private func workerMayRun(_ worker: SessionID, receipt: ExternalDelegationReceipt) -> Bool {
        if workerSessionIsOpen(worker) {
            return true
        }
        let account = receipt.accountID.flatMap(UUID.init(uuidString:)).map(AccountID.init(rawValue:))
            ?? NativeInstructionJournal.shared.records["worker-handoff:" + receipt.id]?.receipt.target.accountID
        // Without an account no backend can be named; the host still knows its own processes.
        return account.map { writerProcessRunning(worker, account: $0) }
            ?? CockpitWriterClaimObservation.hostServes(worker)
    }

    /// A worker the recovery still starts again, with or without its link.
    func awaitsRelaunch(of delegation: String, worker: SessionID, now: Date = Date()) -> Bool {
        let launch = NativeInstructionJournal.shared.records["worker-handoff:" + delegation]?.receipt
        guard awaitsWorkerRelaunch(worker) || launch.map({ awaitsUnlinkedRelaunch($0, delegation: delegation) }) == true
        else {
            CockpitDelegationStates.relaunchWaits[delegation] = nil
            return false
        }
        return !CockpitDelegationStates.relaunchWaitOver(delegation, now: now)
    }

    private func reconcileStartedWorkers(
        _ receipts: [ExternalDelegationReceipt], pendingReports: Set<String>, in inbox: DelegationInbox,
    ) async {
        let silent = !UserDefaults.cockpit.bool(forKey: CockpitDelegationStates.sweepKey)
        for receipt in receipts where [.started, .ended].contains(receipt.state) {
            guard let worker = workerID(of: receipt) else { continue }
            if receipt.state == .ended {
                guard delegationWorkerRevives(worker), receipt.report == nil else { continue }
                var returned = receipt
                (returned.state, returned.reason) = (.started, nil)
                // A worker that came back is a new case: it can be asked, and a second loss is told.
                (returned.reportNudgedAt, returned.ownerNotifiedAt) = (nil, nil)
                Self.saveExternalReceipt(&returned, in: inbox)
                continue
            }
            let awaits = awaitsRelaunch(of: receipt.id, worker: worker)
            if await endStoppedWorker(
                receipt, worker: worker, awaitsRelaunch: awaits, pendingReports: pendingReports, in: inbox,
            ) {
                continue
            }
            if CockpitDelegationStates.endsLostWorker(
                receipt, pendingReports: pendingReports, sessionOpen: workerMayRun(worker, receipt: receipt),
                awaitsRelaunch: awaits,
            ) {
                await endLostWorker(receipt, worker: worker, silent: silent, in: inbox)
            } else if !awaits, !pendingReports.contains(receipt.id), !CockpitWriterClaimObservation.evidencePending {
                noteHiddenWorker(receipt, worker: worker, in: inbox)
            }
        }
        // Scopes first asked about here are read by the next pass: it still belongs to the silent sweep.
        if !CockpitWriterClaimObservation.evidencePending {
            UserDefaults.cockpit.set(true, forKey: CockpitDelegationStates.sweepKey)
        }
    }

    /// A visible worker tile resting under its own confirmed stop ends its delegation with one abort report,
    /// linked or not (TC#125); a stopped but open tile no longer stays `started` with a reminder only.
    private func endStoppedWorker(
        _ receipt: ExternalDelegationReceipt, worker: SessionID, awaitsRelaunch: Bool, pendingReports: Set<String>,
        in inbox: DelegationInbox,
    ) async -> Bool {
        // Only a tile under its own control stop reads its processes: every other worker passes at once.
        guard workspaceTiles.isVisible(worker), let session = workspaceSessions.first(where: { $0.id == worker }),
              let origin = ownSessionStopOrigin(session), origin == .control else { return false }
        let account = receipt.accountID.flatMap(UUID.init(uuidString:)).map(AccountID.init(rawValue:))
            ?? session.accountID
        guard CockpitStoppedWorkerReceipt.endsStoppedDelegation(
            receipt, hasReport: pendingReports.contains(receipt.id), stopOrigin: origin,
            restsStopped: restsStopped(session), processRunning: writerProcessRunning(worker, account: account),
            awaitsRelaunch: awaitsRelaunch,
        ) else { return false }
        return await settleStoppedWorker(
            session, stoppedBy: CockpitWorkerLinks.shared.links[worker]?.parent, inbox: inbox,
            cause: CockpitStoppedWorkerReceipt.workerStopped, receipt: receipt,
        )
    }

    /// The origin of the tile's own session stop; nil under a project or global stop, which the user lifts.
    private func ownSessionStopOrigin(
        _ session: WorkspaceSession, latch: CockpitScopeStopLatch = .shared,
    ) -> CockpitStopOrigin? {
        guard !CockpitGlobalStopPolicy.shared.isStopped, !latch.loadFailed, latch.persistenceErrorType == nil,
              latch.state.sessions.contains(session.id), !latch.state.projects.contains(session.projectID)
        else { return nil }
        return latch.state.origins?.sessions[session.id].flatMap(CockpitStopOrigin.init(rawValue:))
    }

    private func noteHiddenWorker(_ receipt: ExternalDelegationReceipt, worker: SessionID, in inbox: DelegationInbox) {
        let note = CockpitDelegationStates.hiddenNote(
            receipt, tileVisible: workspaceTiles.isVisible(worker), now: Date(),
        )
        guard note != .keep, var current = inbox.externalReceipt(id: receipt.id), current.state == .started
        else { return }
        current.attention = note == .show ? CockpitDelegationStates.hiddenWorker : nil
        try? inbox.save(current)
    }

    private func endLostWorker(
        _ receipt: ExternalDelegationReceipt, worker: SessionID, silent: Bool, in inbox: DelegationInbox,
    ) async {
        let launch = await (try? NativeInstructionJournal.shared.lookup("worker-handoff:" + receipt.id))?.receipt
        let place = launch?.launchPlan
            .map { [$0.workingDirectory, $0.branch].compactMap(\.self).joined(separator: ", Branch ") }
        let reason = CockpitDelegationStates.endedReason(
            session: worker.rawValue.uuidString, place: place ?? receipt.workingDirectory,
        )
        // The pass's snapshot may be old by now: a report that arrived since stays, unannounced.
        guard var ended = inbox.externalReceipt(id: receipt.id), ended.state == .started else { return }
        (ended.state, ended.reason, ended.attention) = (.ended, reason, nil)
        // Session delegations name no project; the worker's plan does, also once all tiles are closed.
        ended.projectID = ended.projectID ?? launch?.target.projectID.rawValue.uuidString
        // A parent-less worker's end reaches the chat once through noticeEndedOrchestratorWorkers.
        let notifies = !silent && ended.ownerNotifiedAt == nil && !CockpitGlobalWorkerReceipt.isCoordinatorOwned(ended)
        if silent {
            // Old receipts stay old: their last real change keeps them out of what is current.
            guard (try? inbox.save(ended)) != nil else { return }
        } else {
            ended.ownerNotifiedAt = ended.ownerNotifiedAt ?? Date()
            Self.saveExternalReceipt(&ended, in: inbox)
        }
        CockpitOrchestrationLog.logger.notice("delegation \(receipt.id, privacy: .public) ended: no session, no report")
        if notifies {
            await notifyDelegationOwner(ended, "[Cockpit] Auftrag \(receipt.id) ohne Ergebnis beendet: \(reason)")
        }
    }
}
