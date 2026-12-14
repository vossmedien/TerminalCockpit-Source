import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// One request to report, then one message to whoever asked. Both are kept on the receipt.
enum CockpitReportFollowUp {
    enum Rest: Equatable {
        case busy
        /// Ready or finished: it can be asked.
        case resting(since: Date)
        /// Stopped or asleep: nothing is typed into it, so its requester hears of it directly.
        case stopped(since: Date)
    }

    enum Step: Equatable {
        case none, nudge, notifyOwner
    }

    static let nudgeAfter: TimeInterval = 10 * 60
    static let ownerAfter: TimeInterval = 20 * 60

    static func step(
        rest: Rest, nudgedAt: Date?, ownerNotifiedAt: Date?, blocked: Bool, now: Date,
    ) -> Step {
        guard ownerNotifiedAt == nil else { return .none }
        switch rest {
        case .busy:
            return .none
        case let .stopped(since):
            return now.timeIntervalSince(since) >= nudgeAfter ? .notifyOwner : .none
        case let .resting(since):
            guard !blocked else { return .none }
            guard let nudgedAt else { return now.timeIntervalSince(since) >= nudgeAfter ? .nudge : .none }
            // A worker that went back to work is not overdue; its next rest gets the same wait.
            return min(now.timeIntervalSince(nudgedAt), now.timeIntervalSince(since)) >= ownerAfter
                ? .notifyOwner : .none
        }
    }

    static func nudge(_ delegation: String) -> String {
        "[Cockpit] Auftrag \(delegation): Du bist bereit, aber es liegt kein Bericht vor. Ist der Auftrag "
            + "abgeschlossen oder blockiert, rufe jetzt genau einmal cockpit_report mit delegation_id "
            + "\"\(delegation)\" auf. Arbeitest du noch daran, mach einfach weiter. Das Cockpit fragt nur einmal."
    }

    static let lostBrief = "Startfehler: Der Worker hat seinen Starttext auch nach einer erneuten Zustellung "
        + "nicht angenommen und arbeitet nicht. Neu delegieren ist sicher; die Session bleibt zur Prüfung offen."

    /// A failure older than this, from before an update that first sees it, ends its delegation unannounced.
    static let failedStartNotice: TimeInterval = 24 * 3600
    /// How long a brief queued in its fresh session may wait for that session's prompt.
    static let freshSessionWait: TimeInterval = 30 * 60

    static func refusedBrief(_ detail: String?) -> String {
        "Startfehler: Der Starttext wurde dem laufenden Worker nicht zugestellt (\(detail ?? "abgelehnt")). "
            + "Er arbeitet nicht; neu delegieren ist sicher."
    }

    /// Why a started, unreported delegation failed to start, or nil: its first brief proven never taken in after
    /// its one redelivery (`CockpitUndeliveredBriefs.lost`), or refused before it was taken in while the worker
    /// ran. Nine workers started on a substitute account sat empty that way (TC#153). Merely unproven or still
    /// on its way is no failed start.
    @MainActor static func failedStart(
        _ receipt: ExternalDelegationReceipt, records: [String: NativeInstructionRecord], lost: Set<String>,
        pendingReports: Set<String> = [], silentAntigravity: Set<String> = [], now: Date = Date(),
    ) -> String? {
        let intent = CockpitFirstBriefWait.intentPrefix + receipt.id
        guard receipt.state == .started, receipt.report == nil, !pendingReports.contains(receipt.id),
              let brief = records[intent]?.receipt else { return nil }
        // `agy` took the brief as start prompt, yet shows neither thread nor work (TC#326).
        if silentAntigravity.contains(receipt.id), brief.phase == .submitted,
           now.timeIntervalSince(brief.updatedAt) >= AntigravitySilentStarts.wait {
            return AntigravitySilentStarts.reason
        }
        if lost.contains(intent), [.submitted, .unknown].contains(brief.phase) {
            return lostBrief
        }
        // Its fresh session was its last chance; one that never takes it in either does not wait for ever.
        if brief.phase == .waiting, brief.recoveredFromRuntimeRevision != nil, brief.unsentRedeliveryAt != nil,
           now.timeIntervalSince(brief.updatedAt) > freshSessionWait {
            return lostBrief
        }
        // `rejected` is written only from `waiting`: no byte of it left for the worker.
        guard brief.phase == .rejected, brief.launchState == .bound, brief.nativeTurnID == nil else { return nil }
        return refusedBrief(brief.detail)
    }

    /// The stored receipt as it is now, not the pass's snapshot: a report that arrived since stays.
    static func endFailedStart(
        _ id: String, reason: String, in inbox: DelegationInbox, now: Date,
    ) -> ExternalDelegationReceipt? {
        guard var receipt = inbox.externalReceipt(id: id), receipt.state == .started, receipt.report == nil
        else { return nil }
        receipt.state = .failedStart
        receipt.reason = ExternalDelegationReceipt.redactedSummary(reason)
        receipt.attention = nil
        receipt.ownerNotifiedAt = receipt.ownerNotifiedAt ?? now
        receipt.updatedAt = now
        return (try? inbox.save(receipt)) == nil ? nil : receipt
    }

    static func attention(worker: String, stopped: Bool, nudged: Bool) -> String {
        let state = stopped ? "ist gestoppt oder schläft" : "ist bereit"
        return "Worker \(worker.prefix(6).uppercased()) \(state) und hat \(nudged ? "trotz Aufforderung " : "")"
            + "nicht berichtet."
    }
}

extension CockpitRootView {
    func followUpRestingWorkers(
        _ receipts: [ExternalDelegationReceipt], pendingReports: Set<String>, in inbox: DelegationInbox, now: Date,
    ) async {
        let journal = NativeInstructionJournal.shared.records
        let launchedAt = recoveryDecisionGate.createdAt
        for receipt in receipts
            where CockpitFirstBriefWait.owesOwnerNotice(receipt, launchedAt: launchedAt, now: now) {
            CockpitOrchestrationLog.logger.notice(
                "delegation \(receipt.id, privacy: .public) owner told: first brief waits",
            )
            await notifyDelegationOwner(receipt, "[Cockpit] Auftrag \(receipt.id): \(CockpitFirstBriefWait.reason)")
        }
        // TC#211: a brief held in a connected tile was only in the receipt; its lead never heard of it.
        for receipt in receipts where FirstBriefHolds.owesOwnerNotice(receipt) {
            CockpitOrchestrationLog.logger
                .notice("delegation \(receipt.id, privacy: .public) owner told: first brief held")
            await notifyDelegationOwner(
                receipt,
                "[Cockpit] Auftrag \(receipt.id): \(receipt.attention ?? FirstBriefHolds.notice)",
            )
        }
        let lost = CockpitUndeliveredBriefs.lost
        let open = receipts.compactMap { receipt -> (ExternalDelegationReceipt, WorkspaceSession)? in
            // A worker whose first brief was not taken in yet owes no report: it is not ready on its work.
            // One whose brief is lost gets the failed start below, never a request for its report.
            guard receipt.state == .started, receipt.report == nil, !pendingReports.contains(receipt.id),
                  !CockpitFirstBriefWait.awaitsAcceptance(receipt.id, records: journal, now: now),
                  !lost.contains(CockpitFirstBriefWait.intentPrefix + receipt.id),
                  let worker = workerID(of: receipt), workspaceTiles.isVisible(worker),
                  let session = workspaceSessions.first(where: { $0.id == worker }) else { return nil }
            return (receipt, session)
        }
        let ended = await endFailedStarts(
            receipts, records: journal, pendingReports: pendingReports, in: inbox, now: now,
        )
        markFailedAntigravityStarts(receipts, endedNow: ended)
        let current = Set(open.map(\.0.id))
        CockpitDelegationStates.restingSince = CockpitDelegationStates.restingSince.filter { current.contains($0.key) }
        for (receipt, session) in open {
            await followUpRestingWorker(receipt, session: session, in: inbox, now: now)
        }
    }

    private func followUpRestingWorker(
        _ receipt: ExternalDelegationReceipt, session: WorkspaceSession, in inbox: DelegationInbox, now: Date,
    ) async {
        if await followUpCreditBlock(receipt, session: session, in: inbox) {
            return
        }
        let rest = workerRest(receipt.id, session: session, now: now)
        let step = CockpitReportFollowUp.step(
            rest: rest, nudgedAt: receipt.reportNudgedAt, ownerNotifiedAt: receipt.ownerNotifiedAt,
            blocked: workerFollowUpIsBlocked(session), now: now,
        )
        // The pass's snapshot may be old by now: a report that arrived since must not be written over.
        guard step != .none, var updated = inbox.externalReceipt(id: receipt.id), updated.state == .started else {
            return
        }
        switch step {
        case .none:
            return
        case .nudge:
            updated.reportNudgedAt = now
            guard (try? inbox.save(updated)) != nil else { return }
            CockpitWorkerLinks.shared.queue(CockpitReportFollowUp.nudge(receipt.id), for: session.id, sender: .cockpit)
            CockpitOrchestrationLog.logger.notice(
                "delegation \(receipt.id, privacy: .public) asked once for its missing report",
            )
        case .notifyOwner:
            let stopped = if case .stopped = rest {
                true
            } else {
                false
            }
            let attention = CockpitReportFollowUp.attention(
                worker: session.id.rawValue.uuidString, stopped: stopped, nudged: receipt.reportNudgedAt != nil,
            )
            updated.attention = attention
            updated.ownerNotifiedAt = now
            guard (try? inbox.save(updated)) != nil else { return }
            CockpitOrchestrationLog.logger.notice("delegation \(receipt.id, privacy: .public) owner told: no report")
            await notifyDelegationOwner(
                updated,
                "[Cockpit] Auftrag \(receipt.id): \(attention) Bitte prüfen; "
                    + "das Cockpit fragt nicht noch einmal nach.",
            )
        }
    }

    /// A first brief the worker's CLI never took in is a failed start (TC#101, TC#153): the delegation
    /// leaves `started` for `failed_start`, which `cockpit_delegation_status` shows, and its requester hears
    /// it once instead of a request to report.
    /// Returns the silent `agy` starts it ended (TC#326).
    private func endFailedStarts(
        _ receipts: [ExternalDelegationReceipt], records: [String: NativeInstructionRecord],
        pendingReports: Set<String>, in inbox: DelegationInbox, now: Date,
    ) async -> Set<String> {
        var ended = Set<String>()
        let lost = CockpitUndeliveredBriefs.lost, silent = silentAntigravityStarts(receipts)
        for receipt in receipts {
            guard let reason = CockpitReportFollowUp.failedStart(
                receipt, records: records, lost: lost, pendingReports: pendingReports,
                silentAntigravity: silent, now: now,
            ), let updated = CockpitReportFollowUp.endFailedStart(receipt.id, reason: reason, in: inbox, now: now)
            else { continue }
            if reason == AntigravitySilentStarts.reason {
                ended.insert(receipt.id)
            }
            CockpitOrchestrationLog.logger.error("delegation \(receipt.id, privacy: .public) failed to start")
            // Told once, and only of a fresh failure: an old one may have been sent again by hand meanwhile.
            let brief = records[CockpitFirstBriefWait.intentPrefix + receipt.id]?.receipt
            guard receipt.ownerNotifiedAt == nil,
                  now.timeIntervalSince(brief?.updatedAt ?? .distantPast) < CockpitReportFollowUp.failedStartNotice
            else { continue }
            await notifyDelegationOwner(updated, "[Cockpit] Auftrag \(receipt.id): \(reason)")
        }
        return ended
    }

    private func workerRest(_ id: String, session: WorkspaceSession, now: Date) -> CockpitReportFollowUp.Rest {
        let status = sessionStatus(for: session)
        guard CockpitUnansweredWorkers.rests(status) else {
            CockpitDelegationStates.restingSince[id] = nil
            return .busy
        }
        let since = CockpitDelegationStates.restingSince[id] ?? now
        CockpitDelegationStates.restingSince[id] = since
        let stopped = !Self.rests(status)
            || CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID)
        guard stopped else { return .resting(since: since) }
        // A worker with a parent may still get its report from the tile's closure, which tells the
        // parent. What the closure keeps, a dirty worktree or an open goal, is told after it had its turn.
        let delay = (orchestration?.state.settings ?? .init()).workerCloseDelay
        let closes = CockpitWorkerLinks.shared.links[session.id] != nil && delay.isFinite
        return .stopped(since: closes ? since.addingTimeInterval(max(delay, 0)) : since)
    }

    /// Whatever keeps a closing tile also keeps a request to report out of it for now.
    private func workerFollowUpIsBlocked(_ session: WorkspaceSession) -> Bool {
        let id = session.id, links = CockpitWorkerLinks.shared
        return tileHoldsUserFocus(id) || waitsForUser(id) || links.approvals.contains { $0.requester == id }
            || links.inputs[id]?.isEmpty == false || userPausedGoal(session)
            || CockpitSessionInputs.isDeliveringGoal(id) || CockpitTypingLock.isHeld(id)
            || CockpitFinishedWorkerClosure.hasOpenChildren(id, links: links.links)
    }

    /// The tile that asked, else the project's lead, else the coordinator's chat: the external agent
    /// itself reads the same from its receipt.
    func notifyDelegationOwner(_ receipt: ExternalDelegationReceipt, _ text: String) async {
        let requester = receipt.requesterSessionID.flatMap(UUID.init(uuidString:)).flatMap { id in
            workspaceSessions.first { $0.id.rawValue == id && workspaceTiles.isVisible($0.id) }
        }
        let project = externalReportProject(receipt)
        // A parent-less worker's delegation is the coordinator's own: no project lead asked for it.
        if requester == nil, CockpitGlobalWorkerReceipt.isCoordinatorOwned(receipt) {
            await orchestration?.noteInChat(text)
            return
        }
        let lead = project.flatMap { project in
            projectLeadIsReachable(project) ? orchestration?.projectLead(for: project).flatMap(projectLeadSession) : nil
        }
        if let target = requester ?? lead {
            CockpitWorkerLinks.shared.queue(text, for: target.id, sender: .cockpit)
        } else {
            await orchestration?.noteInChat(text)
        }
    }
}
