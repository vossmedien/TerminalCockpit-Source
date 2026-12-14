import CockpitInboxFeature
import CoreDomain
import Foundation

/// What a linked worker's report waits for while it stays in the inbox or in `quarantine/` (E2E 2002:
/// six reports stood behind "kept: Bericht wird zugestellt" without any reason). One line per change.
@MainActor
enum CockpitWorkerReportWaits {
    /// Why a closed lead that keeps its report does not start; the first that applies is said.
    enum ClosedLeadHold: String {
        case globalStop = "globaler Stopp aktiv"
        case stopped = "Lead im Bereichsstopp"
        case paused = "Lead manuell pausiert"
        case accountHeld = "Konto des Leads gehalten"
        case switching = "Konto- oder Anbieterwechsel des Leads läuft"
        case restorationFailed = "Wiederherstellung des Leads fehlgeschlagen; Lead-Kachel öffnen"
    }

    private static var reasons: [String: String] = [:]

    /// True when the reason is new for this delegation; only then is it logged.
    @discardableResult
    static func note(_ delegationID: String, report: String, reason: String) -> Bool {
        guard reasons[delegationID] != reason else { return false }
        reasons[delegationID] = reason
        CockpitOrchestrationLog.logger.notice(
            "worker report \(report, privacy: .public) waits: \(reason, privacy: .public)",
        )
        CockpitInboxStuckReports.notice(report: report, reason: reason, source: nil)
        return true
    }

    static func settle(_ delegationID: String) {
        reasons[delegationID] = nil
        CockpitInboxStuckReports.resolve(delegationID)
    }

    static func reason(for delegationID: String) -> String? {
        reasons[delegationID]
    }

    static func closedLeadReason(_ holds: [ClosedLeadHold]) -> String {
        holds.first?.rawValue ?? "Lead wird gestartet"
    }

    /// A report on its way keeps the unreported worker's tile; what it waits for is the kept reason.
    static func flight(pendingFile: Bool, receiptReported: Bool, wait: String?) -> (inFlight: Bool, reason: String?) {
        let inFlight = pendingFile || receiptReported
        return (inFlight, inFlight ? wait.map { "Bericht wartet: " + $0 } : nil)
    }
}

/// `quarantine/` was never read again (TC#148 follow-up): five reports of linked workers stayed there
/// after their recipient was provable again. A report goes back once per run, under its unchanged name,
/// so its unchanged intent delivers it exactly once; one that conflicts again stays in quarantine.
@MainActor
enum CockpitQuarantineRetry {
    enum Verdict: Equatable {
        /// No unreported linked worker waits for it: old or foreign quarantine stays untouched.
        case unrelated
        case waits(String)
        case deliverable
    }

    static let interval: TimeInterval = 60
    /// How long a missing tile counts as still loading (a launch, a reattach) before the report is quarantined.
    static let holdGrace: TimeInterval = 10 * 60
    private static var restored = Set<String>()
    private static var checkedAt = Date.distantPast
    private static var heldSince: [String: Date] = [:]

    static func isDue(now: Date) -> Bool {
        guard now.timeIntervalSince(checkedAt) >= interval else { return false }
        checkedAt = now
        return true
    }

    /// Tests only: the next pass is due again.
    static func resetCheck() {
        checkedAt = .distantPast
    }

    /// Tests only: a new app run, as after a restart.
    static func resetRun() {
        restored = []
        heldSince = [:]
        checkedAt = .distantPast
    }

    /// A conflict whose durable start and link still match comes from a tile not loaded yet (a launch,
    /// a reattach): the report stays pending for `holdGrace`. A conflict of the evidence itself, or a tile
    /// still missing after that, is quarantined; the retry brings it back once the tile is there.
    static func conflictIsTransient(
        evidenceMatches: Bool, workerTileLoaded: Bool, leadTileLoaded: Bool, heldFor: TimeInterval,
    ) -> Bool {
        evidenceMatches && !(workerTileLoaded && leadTileLoaded) && heldFor < holdGrace
    }

    /// Seconds since this report was first held for a missing tile; the first call starts the count.
    static func heldFor(_ report: String, now: Date) -> TimeInterval {
        let since = heldSince[report] ?? now
        heldSince[report] = since
        return now.timeIntervalSince(since)
    }

    static func releaseHold(_ report: String) {
        heldSince[report] = nil
    }

    /// The names restored now.
    @discardableResult
    static func pass(
        _ quarantined: [PendingDelegationReport], in inbox: DelegationInbox,
        verdict: (PendingDelegationReport) async -> Verdict,
    ) async -> [String] {
        var names: [String] = [], delegations = Set<String>()
        for pending in quarantined where !restored.contains(pending.id) {
            // One report of a delegation per pass: the next pass sees it pending and holds a second one.
            guard !delegations.contains(pending.report.delegationID) else { continue }
            switch await verdict(pending) {
            case .unrelated:
                continue
            case let .waits(reason):
                CockpitWorkerReportWaits.note(
                    pending.report.delegationID, report: pending.id, reason: "in Quarantäne, " + reason,
                )
            case .deliverable:
                restored.insert(pending.id)
                delegations.insert(pending.report.delegationID)
                do {
                    try inbox.restoreQuarantinedReport(pending)
                    names.append(pending.id)
                    CockpitOrchestrationLog.logger.notice(
                        "worker report \(pending.id, privacy: .public) restored from quarantine: recipient provable",
                    )
                } catch {
                    CockpitOrchestrationLog.logger.error(
                        "worker report \(pending.id, privacy: .public) stays quarantined: restore failed",
                    )
                }
            }
        }
        return names
    }
}

extension CockpitRootView {
    /// Runs in the report cycle before the listing, so a restored report is delivered in the same pass.
    func restoreQuarantinedWorkerReports(in inbox: DelegationInbox, now: Date = Date()) async {
        guard CockpitQuarantineRetry.isDue(now: now) else { return }
        let (quarantined, pending) = await Task.detached(priority: .utility) {
            (inbox.quarantinedReports(), inbox.pendingReportDelegationIDs())
        }.value
        // Most quarantine is old and unlinked: one index per pass, not a link index rebuild per file (TC#81).
        let links = Dictionary(
            CockpitWorkerLinks.shared.links.values.map { ($0.delegationID, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        let linked = quarantined.filter { pending in
            links[pending.report.delegationID]
                .map { CockpitTilelessWorkerReport.owed(pending.report, link: $0) } == true
        }
        await CockpitQuarantineRetry.pass(linked, in: inbox) { report in
            await quarantinedReportVerdict(report, pendingDelegations: pending, in: inbox)
        }
    }

    /// Handoff, link and lead as the claim needs them; the claim itself still checks everything again.
    func quarantinedReportVerdict(
        _ pending: PendingDelegationReport, pendingDelegations: Set<String>, in inbox: DelegationInbox,
    ) async -> CockpitQuarantineRetry.Verdict {
        let report = pending.report, handoff = "worker-handoff:" + report.delegationID
        guard let worker = CockpitWorkerLinks.shared.worker(for: report.delegationID),
              let link = CockpitWorkerLinks.shared.links[worker], link.handoff?.intentID == handoff,
              CockpitTilelessWorkerReport.owed(report, link: link),
              inbox.agentReceipt(id: report.delegationID) == nil, !supersededStopReport(report, in: inbox)
        else { return .unrelated }
        // The report waiting in the inbox owns the delegation's reason; this one stays quiet behind it.
        guard !pendingDelegations.contains(report.delegationID) else { return .unrelated }
        // A closed worker tile proves no claim; the delivery hands the report to the project's lead instead.
        if !allWorkspaceSessions.contains(where: { $0.id == worker }) {
            return await tilelessReportVerdict(link, worker: worker)
        }
        guard allWorkspaceSessions.contains(where: { $0.id == link.parent }) else {
            return .waits("Lead-Kachel nicht geladen")
        }
        guard !CockpitRuntimeSwitchTransactions.held.contains(link.parent) else {
            return .waits(CockpitWorkerReportWaits.ClosedLeadHold.switching.rawValue)
        }
        // The claim reads the same stored launch, so a report restored here is not quarantined again by it.
        guard let checked = try? await durableWorkerReportAuthority(handoff: handoff, logging: false),
              let launch = checked.launch
        else { return .waits("Start- oder Link-Nachweis passt nicht") }
        // A report claimed before its quarantine is delivered through that record: it must still fit the lead.
        if let stored = try? await NativeInstructionJournal.shared.lookup("worker-report:" + pending.id),
           (try? workerReportAuthority(for: stored, launch: launch, logging: false)) == nil {
            return .waits("gespeicherter Bericht passt nicht zur Lead-Konversation")
        }
        return .deliverable
    }

    /// `conflictingIntent` from a claim: quarantined only when the evidence itself conflicts.
    func quarantineOrHoldConflictingReport(_ pending: PendingDelegationReport, in inbox: DelegationInbox) async {
        let delegation = pending.report.delegationID, handoff = "worker-handoff:" + delegation
        // The stored launch, not the bounded projection: an old launch is evidence, not a conflict. An
        // unreadable store proves no conflict either; the report stays pending for the next pass.
        let launch: NativeInstructionReceipt?
        do { launch = try await NativeInstructionJournal.shared.lookup(handoff)?.receipt }
        catch { return noteWorkerReportWait(pending, reason: "Start-Nachweis nicht lesbar") }
        let worker = CockpitWorkerLinks.shared.worker(for: delegation)
        let link = worker.flatMap { CockpitWorkerLinks.shared.links[$0] }
        if let worker, let link, CockpitQuarantineRetry.conflictIsTransient(
            evidenceMatches: link.handoff?.intentID == handoff && launch?.target.sessionID == worker,
            workerTileLoaded: allWorkspaceSessions.contains { $0.id == worker },
            leadTileLoaded: allWorkspaceSessions.contains { $0.id == link.parent },
            heldFor: CockpitQuarantineRetry.heldFor(pending.id, now: Date()),
        ) {
            noteWorkerReportWait(pending, reason: "Kachel von Worker oder Lead nicht geladen")
            return
        }
        CockpitQuarantineRetry.releaseHold(pending.id)
        do {
            try inbox.quarantineReport(pending)
            noteWorkerReportWait(pending, reason: "in Quarantäne, Start- oder Link-Nachweis widerspricht")
            CockpitOrchestrationLog.logger.notice(
                "worker report \(pending.id, privacy: .public) quarantined: start or link evidence conflicts",
            )
        } catch {
            CockpitOrchestrationLog.logger.error(
                "worker report \(pending.id, privacy: .public) stays pending: quarantine failed",
            )
        }
    }

    func noteWorkerReportWait(_ pending: PendingDelegationReport, reason: String) {
        CockpitWorkerReportWaits.note(pending.report.delegationID, report: pending.id, reason: reason)
    }

    /// A sleeping lead wakes first; a closed one starts and claims the report once it runs. Either way the
    /// report stays in the inbox and says what it waits for; a stopped or held lead is never started.
    func leadTakesWorkerReport(_ pending: PendingDelegationReport, parent: SessionID) async -> Bool {
        // A stop of a lead that does not run is said before any wake: the wake refuses it anyway. A pause
        // still wakes a sleeping lead, as before; only its start stays with `closedLeadKeepsReport`.
        let stops: Set<CockpitWorkerReportWaits.ClosedLeadHold> = [.globalStop, .stopped]
        if runtimeStore.runtime(for: parent)?.lifecycle.isRunning != true,
           let stop = closedLeadHolds(parent).first(where: stops.contains) {
            noteWorkerReportWait(pending, reason: stop.rawValue)
            return false
        }
        guard leadIsHeld(parent) || !wakeSleepingTargetForDelivery(parent) else {
            noteWorkerReportWait(pending, reason: "Lead wird geweckt")
            return false
        }
        guard await closedLeadKeepsReport(parent) else {
            CockpitWorkerReportWaits.settle(pending.report.delegationID)
            CockpitQuarantineRetry.releaseHold(pending.id)
            return true
        }
        noteWorkerReportWait(pending, reason: CockpitWorkerReportWaits.closedLeadReason(closedLeadHolds(parent)))
        return false
    }

    private func closedLeadHolds(_ parent: SessionID) -> [CockpitWorkerReportWaits.ClosedLeadHold] {
        guard let session = workspaceSessions.first(where: { $0.id == parent }) else { return [] }
        let holds: [(CockpitWorkerReportWaits.ClosedLeadHold, Bool)] = [
            (.globalStop, CockpitGlobalStopPolicy.shared.isStopped), (.stopped, scopeStopped(session)),
            (.paused, CockpitManualGoalPauses.holds(session)),
            (.accountHeld, accountHold(session.accountID) != nil),
            (.switching, CockpitRuntimeSwitchTransactions.held.contains(session.id)),
            (.restorationFailed, !Self.leadAwaitsRestoration(session)),
        ]
        return holds.filter(\.1).map(\.0)
    }
}
