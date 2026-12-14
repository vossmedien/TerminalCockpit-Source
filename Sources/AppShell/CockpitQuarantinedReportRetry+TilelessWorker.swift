import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// A linked worker's report whose worker tile is closed never gets the worker-report authority: that
/// authority binds the live worker tile (`workerReportAuthority(handoff:)`). Build 2011 kept 15 such reports
/// in `Delegations/` and 16 in `quarantine/` without end; their leads never heard of them (TC#148 (b)). The
/// report still reaches the project's current lead exactly once, as a Cockpit notice under one journal
/// intent per report file: stored first, then delivered at the lead's readiness (pause, STOP, reserve),
/// also after a restart. Only then is the file acknowledged; a notice already stored settles its file.
@MainActor
enum CockpitTilelessWorkerReport {
    /// How long a missing worker tile counts as still loading (a launch, a reattach after a restart).
    static let grace: TimeInterval = CockpitQuarantineRetry.holdGrace
    private static var missingSince: [String: Date] = [:]

    /// True once the worker tile has stayed missing for `grace`; the first call starts the count.
    static func tileGone(_ report: String, now: Date) -> Bool {
        let since = missingSince[report] ?? now
        missingSince[report] = since
        return now.timeIntervalSince(since) >= grace
    }

    /// One notice per report file, inside the external report scope (`ExternalReportLeadNotice.isIntent`):
    /// a crash before the acknowledgement finds its own notice, and a later report of the same delegation
    /// (a reopened worker's own after its stop's end report) is a notice of its own.
    static func intentID(_ pending: PendingDelegationReport) -> String {
        ExternalReportLeadNotice.intentID(pending.report.delegationID) + "@report:" + pending.id
    }

    static func forget(_ report: String) {
        missingSince[report] = nil
    }

    /// Tests only: a new app run, or a tile missing since `date`.
    static func reset() {
        missingSince = [:]
    }

    static func seen(_ report: String, missingSince date: Date) {
        missingSince[report] = date
    }

    /// The end report of an ended worker marks its link when it is written, not when it is delivered
    /// (`finishEndedWorker`): such a link reads as reported although the lead never got anything. That
    /// report is the one whose submission set `reportedAt`, within the file's one-second timestamp. It
    /// never says `success`: a worker's own result is never taken for it.
    static func markedBySubmission(_ report: DelegationReport, link: WorkerLink) -> Bool {
        guard link.reported, let marked = link.reportedAt, let outcome = report.outcome,
              [.cancelled, .timeout].contains(outcome), link.outcome == outcome else { return false }
        return abs(marked.timeIntervalSince(report.createdAt)) < 2
    }

    /// Whether the lead still gets this report: an unreported link, or the end report that marked it.
    static func owed(_ report: DelegationReport, link: WorkerLink) -> Bool {
        !link.reported || markedBySubmission(report, link: link)
    }

    static func text(_ report: DelegationReport, link: WorkerLink) -> String {
        let result = WorkerResultMessage.render(
            delegationID: report.delegationID, provider: link.provider, outcome: report.outcome ?? .success,
            summary: report.summary, path: report.path ?? link.worktree, nextStep: report.nextStep,
        )
        return "[Cockpit] Rückgabe eines Workers, dessen Kachel geschlossen ist; sie kommt deshalb als "
            + "Cockpit-Nachricht an den Projekt-Lead.\n" + result
            + "\n\nRückfragen an den Worker gehen nicht mehr; prüfe Artefakt und Branch selbst."
    }
}

extension CockpitRootView {
    /// A refused report stays in `quarantine/` with its named reason instead of cycling through the inbox.
    func tilelessReportVerdict(_ link: WorkerLink, worker: SessionID) async -> CockpitQuarantineRetry.Verdict {
        do {
            if let refusal = try await tilelessReportRefusal(link, worker: worker) {
                return .waits("Worker-Kachel geschlossen, " + refusal)
            }
        } catch {
            return .waits("Versandjournal nicht lesbar")
        }
        return tilelessReportLead(link) == nil
            ? .waits("Worker-Kachel geschlossen, kein Projekt-Lead gebunden") : .deliverable
    }

    /// The project's current lead tile, when a lead is bound and open.
    func tilelessReportLead(_ link: WorkerLink) -> (ProjectLeadBinding, WorkspaceSession)? {
        guard let project = link.projectID, let binding = orchestration?.projectLead(for: project),
              let lead = projectLeadSession(binding) else { return nil }
        return (binding, lead)
    }

    /// False while the worker tile is loaded: the report takes the worker-report claim. Otherwise this path
    /// owns the report: it waits with a named reason, goes to the lead once, or ends in `quarantine/`.
    func deliverTilelessWorkerReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox) async -> Bool {
        let report = pending.report
        guard let worker = CockpitWorkerLinks.shared.worker(for: report.delegationID),
              let link = CockpitWorkerLinks.shared.links[worker] else { return false }
        let intent = CockpitTilelessWorkerReport.intentID(pending)
        guard !allWorkspaceSessions.contains(where: { $0.id == worker }) else {
            CockpitTilelessWorkerReport.forget(pending.id)
            // A tile reopened after a crash: the notice it got while closed stands, the claim adds no second.
            guard await (try? Self.liveExternalReportLeadNotice(intent)) == true else { return false }
            finishTilelessReport(pending, link: link, worker: worker, in: inbox)
            return true
        }
        guard CockpitTilelessWorkerReport.tileGone(pending.id, now: .now) else {
            noteWorkerReportWait(pending, reason: "Worker-Kachel nicht geladen")
            return true
        }
        guard await !settlesTilelessReportEarly(pending, intent: intent, link: link, worker: worker, in: inbox)
        else { return true }
        guard let (binding, lead) = tilelessReportLead(link) else {
            noteWorkerReportWait(pending, reason: "Worker-Kachel geschlossen, kein Projekt-Lead gebunden")
            return true
        }
        // The enqueue refuses a stopped lead; the stop is the wait, named once.
        guard !scopeStopped(lead) else {
            noteWorkerReportWait(pending, reason: CockpitWorkerReportWaits.ClosedLeadHold.stopped.rawValue)
            return true
        }
        if let wait = await sendTilelessReportNotice(report, intent: intent, link: link, to: (binding, lead)) {
            noteWorkerReportWait(pending, reason: wait)
            return true
        }
        finishTilelessReport(pending, link: link, worker: worker, in: inbox)
        let leadID = lead.id.rawValue.uuidString
        CockpitOrchestrationLog.logger.notice(
            "worker report \(pending.id, privacy: .public) to lead \(leadID, privacy: .public): worker tile closed",
        )
        return true
    }

    /// True when the report needs no notice: settled, refused into `quarantine/`, or waiting for the journal.
    private func settlesTilelessReportEarly(
        _ pending: PendingDelegationReport, intent: String, link: WorkerLink, worker: SessionID,
        in inbox: DelegationInbox,
    ) async -> Bool {
        let report = pending.report
        guard !supersededStopReport(report, in: inbox) else {
            acknowledgeOrLog(pending, in: inbox)
            return true
        }
        do {
            // Stored before a crash ended the run, or the same content reached the lead under another intent
            // (TC#398): the lead has it, only the file is left to settle.
            if try await Self.liveExternalReportLeadNotice(intent)
                || CockpitExternalReportNoticeLedger.shared.delivered(report) {
                finishTilelessReport(pending, link: link, worker: worker, in: inbox)
                return true
            }
        } catch {
            noteWorkerReportWait(pending, reason: "Versandjournal nicht lesbar")
            return true
        }
        // An ended worker's end report marked its link when written, not when delivered.
        guard reportStillOwed(report, link: link, in: inbox)
            || CockpitTilelessWorkerReport.markedBySubmission(report, link: link) else {
            // The lead already has this delegation's report: this one would be a second. Kept for review.
            quarantineTilelessReport(pending, in: inbox, reason: "link already reported")
            return true
        }
        do {
            guard let refusal = try await tilelessReportRefusal(link, worker: worker) else { return false }
            quarantineTilelessReport(pending, in: inbox, reason: refusal)
        } catch {
            noteWorkerReportWait(pending, reason: "Versandjournal nicht lesbar")
        }
        return true
    }

    /// Why this path may not speak for the worker, or nil; throws while the journal cannot be read. Only a
    /// report of the worker the journal launched under this delegation's handoff goes on, and only to a lead:
    /// a worker's own worker reports to its parent worker, which a project lead notice would bypass.
    func tilelessReportRefusal(_ link: WorkerLink, worker: SessionID) async throws -> String? {
        let handoff = "worker-handoff:" + link.delegationID
        guard link.handoff?.intentID == handoff,
              let launch = try await NativeInstructionJournal.shared.lookup(handoff)?.receipt,
              launch.intentID == handoff, launch.target.sessionID == worker else { return "no durable launch" }
        return CockpitWorkerLinks.shared.links[link.parent] == nil ? nil : "parent is a worker"
    }

    /// The lead has the notice: the link is marked once (also after a crash before its mark), then the file.
    private func finishTilelessReport(
        _ pending: PendingDelegationReport, link: WorkerLink, worker: SessionID, in inbox: DelegationInbox,
    ) {
        if reportStillOwed(pending.report, link: link, in: inbox) {
            CockpitWorkerLinks.shared.finish(worker, outcome: pending.report.outcome ?? .success)
        }
        settleTilelessReport(pending, in: inbox)
    }

    private func settleTilelessReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox) {
        acknowledgeOrLog(pending, in: inbox)
        CockpitWorkerReportWaits.settle(pending.report.delegationID)
        CockpitTilelessWorkerReport.forget(pending.id)
    }

    /// Nil once the notice is stored for the lead; else the wait.
    private func sendTilelessReportNotice(
        _ report: DelegationReport, intent: String, link: WorkerLink, to lead: (ProjectLeadBinding, WorkspaceSession),
    ) async -> String? {
        let text = CockpitTilelessWorkerReport.text(report, link: link)
        var native = await makeNativeInstructionReceipt(
            intentID: intent, payloadIdentity: ExternalReportLeadNotice.payloadIdentity(report.delegationID),
            text: text, into: lead.1, authorizationID: report.delegationID,
            authorizationScope: ExternalReportLeadNotice.scope,
        )
        native.projectLead = lead.0
        let phase = await enqueueNativeInstruction(native, text: text, sender: .cockpit).phase
        guard ExternalReportLeadNotice.counts(phase)
        else { return "Lead-Nachricht nicht angenommen (\(phase.rawValue))" }
        CockpitExternalReportNoticeLedger.shared.record(report)
        return nil
    }

    private func quarantineTilelessReport(
        _ pending: PendingDelegationReport, in inbox: DelegationInbox, reason: String,
    ) {
        CockpitTilelessWorkerReport.forget(pending.id)
        do {
            try inbox.quarantineReport(pending)
            CockpitWorkerReportWaits.settle(pending.report.delegationID)
            CockpitOrchestrationLog.logger.notice(
                "worker report \(pending.id, privacy: .public) quarantined: \(reason, privacy: .public)",
            )
        } catch {
            noteWorkerReportWait(pending, reason: "Quarantäne fehlgeschlagen")
        }
    }
}
