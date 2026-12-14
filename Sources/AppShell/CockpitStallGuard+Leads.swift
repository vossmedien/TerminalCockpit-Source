import CoreDomain
import Foundation

/// TC#148: leads have no goal of their own, so the sweep never saw one that stood still with work waiting
/// (22.11.2026: the Terminal Cockpit lead idle for hours with acceptances open). A lead counts only with
/// open work it never reacted to, older than the idle limit: a worker report claimed for it and newer than
/// its own last activity, or an input still waiting while it was idle for the limit. Leads of resting
/// projects without such work stay asleep; one wake per piece of work (the episode is the newest open
/// work, not the lead's activity), a second sweep on the same work only reports it.
extension CockpitStallGuard {
    struct Lead: Equatable, Sendable {
        var id: SessionID
        var label: String
        var projectID: ProjectID
        var isClaude = true
        var busy = false
        var waitsForUser = false
        var lastActivity: Date?
        /// The newest open work and how many items wait.
        var openWorkSince: Date?
        var openWork = 0
        /// The newest waiting input. It may have arrived during a turn, so activity after it proves no reaction.
        var newestInput: Date?
        /// A stop, empty account or user draft: not the watchdog's to override.
        var blocker: String?
    }

    static func assess(_ lead: Lead, now: Date, idleLimit: TimeInterval, asleep: [DateInterval] = []) -> Finding? {
        guard lead.openWork > 0, !lead.busy, !lead.waitsForUser,
              let work = stalledWork(of: lead, now: now, idleLimit: idleLimit, asleep: asleep) else { return nil }
        var finding = Finding(
            kind: .idleLead, subject: lead.id.rawValue.uuidString, episode: work, label: lead.label,
            projectID: lead.projectID, sessionID: lead.id,
            reason: String(
                localized: "Lead untätig trotz offener Arbeit: \(lead.openWork) offen seit \(stamp(work)).",
                bundle: .main,
            ),
            action: "", remedy: lead.isClaude ? .wakeLead(lead.id) : .report,
        )
        if let blocker = lead.blocker {
            finding.reason += " " + blocker
            finding.remedy = .report
        }
        if finding.remedy == .report {
            finding.action = String(localized: "Lead-Kachel öffnen und die offene Arbeit abnehmen.", bundle: .main)
        }
        return finding
    }

    /// The episode: the newest work if the lead never reacted to it, else the newest input it sat idle on.
    /// A report it handled therefore never re-wakes it for an input that already had its wake.
    private static func stalledWork(
        of lead: Lead, now: Date, idleLimit: TimeInterval, asleep: [DateInterval],
    ) -> Date? {
        let activity = lead.lastActivity ?? .distantPast
        let idle = { (since: Date) in awake(from: since, to: now, asleep: asleep) >= idleLimit }
        if let work = lead.openWorkSince, idle(work), activity < work {
            return work
        }
        guard let input = lead.newestInput, idle(input), idle(activity) else { return nil }
        return input
    }

    static let leadContinuation = "[Cockpit-Wächter] Für dich liegt offene Arbeit (Worker-Reports, Notizen oder "
        + "Abnahmen), auf die du seit über einer Stunde nicht reagiert hast. Prüfe sie mit cockpit_delegation_status "
        + "bzw. cockpit_tasks und arbeite sie ab; wartet etwas auf den Nutzer, sag es einmal."

    @MainActor static var lastLeadWakeSignature: [SessionID: LeadWakeSignature] = [:]

    struct LeadWakeSignature: Equatable {
        let openWorkSince: Date?
        let newestInput: Date?
        let wokenAt: Date
    }
}

extension CockpitRootView {
    /// The bound lead of every project with open work for it; a lead without any costs no read.
    func stallGuardLeads() async -> [CockpitStallGuard.Lead] {
        guard !CockpitGlobalStopPolicy.shared.isStopped else { return [] }
        let bindings = orchestration?.state.settings.projectLeads ?? []
        let statuses = sessionPresentationFacts().statuses
        let waiting = NativeInstructionJournal.shared.waitingRecords()
        let links = CockpitWorkerLinks.shared.links.values
        let week = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        var leads: [CockpitStallGuard.Lead] = []
        for binding in bindings {
            guard let session = workspaceSessions.first(where: { $0.id == binding.sessionID }),
                  workspaceTiles.isVisible(session.id), !scopeStopped(session),
                  !CockpitScopeStopLatch.shared.isStopped(project: session.projectID) else { continue }
            let busy = statuses[session.id]?.isBusy == true || ClaudeActivityMonitor.shared.working
                .contains(session.id)
            let waits = statuses[session.id] == .waiting || waitsForUser(session.id)
            guard !busy, !waits else { continue }
            let inputs = waiting.filter { $0.receipt.target.sessionID == session.id }.map(\.receipt.queuedAt)
            let reports = links.filter {
                $0.parent == session.id && $0.reported && $0.accepted != true && ($0.reportedAt ?? .distantPast) > week
            }.compactMap(\.reportedAt)
            let work = inputs + reports
            guard let newest = work.max() else { continue }
            var lead = CockpitStallGuard.Lead(
                id: session.id, label: "\(session.project) · \(session.session)", projectID: session.projectID,
                isClaude: session.isClaudeSession, openWorkSince: newest, openWork: work.count,
            )
            lead.newestInput = inputs.max()
            lead.busy = busy
            lead.waitsForUser = waits
            lead.lastActivity = await stallGuardLastActivity(session)
            lead.blocker = scopeStopped(session)
                ? String(localized: "Die Kachel ist gestoppt (Bereichs- oder Nutzerstopp).", bundle: .main)
                : stallGuardAccountEmpty(session.accountID, session: session.id) ?? stallGuardOwner(session)
            CockpitStallGuard.lastLeadWakeSignature[session.id] = .init(
                openWorkSince: newest, newestInput: lead.newestInput,
                wokenAt: CockpitStallGuard.lastLeadWakeSignature[session.id]?.wokenAt ?? .distantPast,
            )
            leads.append(lead)
        }
        return leads
    }

    /// A sleeping lead wakes at once (urgent: no batch window, no queued input would retry it); the
    /// continuation then waits for its ready prompt. False when the lead neither runs nor can be woken:
    /// the finding then goes to the inbox instead.
    func wakeStalledLead(_ id: SessionID, now: Date = Date()) -> Bool {
        guard !CockpitGlobalStopPolicy.shared.isStopped,
              let session = workspaceSessions.first(where: { $0.id == id }),
              !scopeStopped(session), !CockpitScopeStopLatch.shared.isStopped(project: session.projectID)
        else { return false }
        if let previous = CockpitStallGuard.lastLeadWakeSignature[id],
           now >= previous.wokenAt,
           now.timeIntervalSince(previous.wokenAt) < CockpitStallGuard.configuredIdleLimit {
            return false
        }
        let running = runtimeStore.runtime(for: id)?.lifecycle.isRunning == true
        guard running || wakeSleepingTargetForDelivery(id, urgent: true) else { return false }
        CockpitStallGuard.lastLeadWakeSignature[id] = .init(
            openWorkSince: CockpitStallGuard.lastLeadWakeSignature[id]?.openWorkSince,
            newestInput: CockpitStallGuard.lastLeadWakeSignature[id]?.newestInput,
            wokenAt: now,
        )
        sendToClaudeWhenReady(CockpitStallGuard.leadContinuation, sessionID: id, seconds: 600)
        return true
    }
}
