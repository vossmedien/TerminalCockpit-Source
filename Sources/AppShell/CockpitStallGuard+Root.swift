import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation

@MainActor
enum CockpitStallGuardRun {
    static let launchedAt = Date()
    static var sweeping = false
}

extension CockpitRootView {
    /// The watchdog slot, once a minute: rule changes and the release queue watch every pass, the stall sweep
    /// once an hour.
    func runWatchdogSlot() async {
        CockpitWatchdogSleepClock.sample()
        await observeStallActivity()
        await persistStallActivityIfDue()
        await announceRoleChanges()
        await runStallGuard()
        await watchReleaseQueues()
    }

    /// One sweep over every visible tile and delegation of all projects. Under the launch hold or STOP it
    /// does nothing; each action goes through a path that repeats its own binding and STOP checks.
    func runStallGuard(now: Date = Date()) async {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              CockpitGlobalStopPolicy.shared.workPermit() != nil, !CockpitStallGuardRun.sweeping else { return }
        var ledger = await Task.detached(priority: .utility) { CockpitStallGuardLedger.load() }.value
        guard CockpitStallGuard.isDue(
            lastSweep: ledger.lastSweep, launchedAt: CockpitStallGuardRun.launchedAt, now: now,
            interval: CockpitStallGuard.sweepInterval,
        ) else { return }
        CockpitStallGuardRun.sweeping = true
        defer { CockpitStallGuardRun.sweeping = false }
        ledger.lastSweep = now
        let idleLimit = CockpitStallGuard.configuredIdleLimit
        let tiles = await stallGuardTiles(now: now, idleLimit: idleLimit)
        let delegations = await stallGuardDelegations()
        let leads = await stallGuardLeads()
        let findings = CockpitStallGuard.assess(
            tiles: tiles, delegations: delegations, leads: leads, acted: Set(ledger.acted.keys), now: now,
            idleLimit: idleLimit, asleep: CockpitWatchdogSleepClock.phases,
        )
        let retried = CockpitStallGuard.retried(
            delegations, acted: Set(ledger.acted.keys), now: now, idleLimit: idleLimit,
            asleep: CockpitWatchdogSleepClock.phases,
        )
        let reported = await settleStalls(findings, ledger: &ledger, now: now)
        let woken = findings.filter { finding in
            if case .wakeLead = finding.remedy {
                return !reported.contains(finding)
            }
            return false
        }.count
        let line = "stall-guard sweep: \(tiles.count) goal tiles, \(delegations.count) delegations, "
            + "\(leads.count) leads with open work, \(findings.count) stalls, \(woken) leads woken"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        await publishStallReports(reported, retried: retried, ledger: &ledger, now: now)
        ledger.activity = CockpitStallGuardActivity.stored
        CockpitStallGuardActivity.savedAt = now
        let finished = ledger
        await Task.detached(priority: .utility) { finished.save() }.value
    }

    /// Acts on what an existing path can solve and returns what is left for the inbox.
    private func settleStalls(
        _ findings: [CockpitStallGuard.Finding], ledger: inout CockpitStallGuardLedger, now: Date,
    ) async -> [CockpitStallGuard.Finding] {
        var reports: [CockpitStallGuard.Finding] = []
        var reopens = 0
        var touched = Set<SessionID>()
        for finding in findings {
            switch finding.remedy {
            case .report:
                reports.append(finding)
            case let .continueGoal(id):
                guard touched.insert(id).inserted else { reports.append(finding); continue }
                continueStalledGoal(id)
                ledger.noteActed(finding.key, now: now)
                ledger.record(finding, action: "fortsetzen", outcome: "gesendet", now: now)
            case let .wakeLead(id):
                guard touched.insert(id).inserted else { reports.append(finding); continue }
                guard wakeStalledLead(id) else {
                    reports.append(finding)
                    continue
                }
                ledger.noteActed(finding.key, now: now)
                ledger.record(finding, action: "Lead wecken", outcome: "gesendet", now: now)
            case let .reopen(id, continues):
                // Past the sweep's limit it stays visible in the inbox until a later sweep reopens it.
                guard reopens < CockpitStallGuard.reopensPerSweep, touched.insert(id).inserted else {
                    reports.append(finding)
                    continue
                }
                let outcome = await reopenStalledTile(id, finding: finding, continues: continues)
                ledger.record(finding, action: "wieder öffnen", outcome: outcome ?? "abgelehnt", now: now)
                if outcome != nil {
                    reopens += 1
                    ledger.noteActed(finding.key, now: now)
                } else {
                    reports.append(finding)
                }
            }
        }
        return reports
    }

    /// One inbox entry per subject; entries whose subject moves again are resolved.
    private func publishStallReports(
        _ reports: [CockpitStallGuard.Finding], retried: Set<String>, ledger: inout CockpitStallGuardLedger,
        now: Date,
    ) async {
        guard let projection = automation?.inboxProjection else { return }
        var inboxReports: [CockpitStallGuard.Finding] = []
        var withLead = Set<String>()
        for finding in reports {
            if settleWithLead(finding, retried: retried, ledger: &ledger, now: now) {
                withLead.insert(finding.eventID)
            } else {
                inboxReports.append(finding)
            }
        }
        let open = Set(inboxReports.map(\.eventID))
        CockpitStallGuard.publishing = open
        for finding in inboxReports {
            do {
                try await projection.upsertIfChanged(CockpitStallGuard.event(finding, now: now))
                if !ledger.openEvents.contains(finding.eventID) {
                    ledger.record(finding, action: "Eingang", outcome: finding.reason, now: now)
                }
            } catch {
                CockpitOrchestrationLog.logger.error("stall-guard inbox: \(error.localizedDescription)")
            }
        }
        for id in ledger.openEvents where !open.contains(id) {
            try? await projection.upsertIfChanged(
                CockpitStallGuard.resolvedEvent(id: id, now: now, toLead: withLead.contains(id)),
            )
        }
        ledger.openEvents = open.sorted()
    }

    /// TC#346: a stall of a worker without process goes to its project's lead, not the user's inbox; a
    /// `started` delegation the watchdog already tried to revive ends (`ended`) while its process stays gone.
    /// False when the project has no bound lead (or the worker is that lead): the inbox keeps it then.
    /// Synchronous on the main actor: between the running check and the close no reopen can start.
    private func settleWithLead(
        _ finding: CockpitStallGuard.Finding, retried: Set<String>, ledger: inout CockpitStallGuardLedger,
        now: Date,
    ) -> Bool {
        guard let worker = finding.sessionID,
              CockpitStallGuard.leadOwns(finding, workerRunning: hygieneCountsAsRunning(worker)),
              let project = finding.projectID, let binding = orchestration?.projectLead(for: project),
              let lead = projectLeadSession(binding), lead.id != worker else { return false }
        var closed = false
        if let id = CockpitStallGuard.closedDelegation(finding, retried: retried),
           DelegationInbox.standard.closeStall(id: id, reason: finding.reason, now: now)?.state == .ended {
            closed = true
            ledger.record(finding, action: "Delegation beenden", outcome: "ended", now: now)
        }
        let key = CockpitStallGuard.leadKey(finding, closed: closed)
        if ledger.acted[key] == nil {
            CockpitWorkerLinks.shared.queue(
                CockpitStallGuard.leadNote(finding, closed: closed), for: lead.id, sender: .cockpit,
            )
            wakeSleepingTargetForDelivery(lead.id)
            ledger.noteActed(key, now: now)
            ledger.record(finding, action: "an Lead", outcome: lead.session, now: now)
        }
        return true
    }

    /// The Claude tile's own continuation path; it waits for a ready prompt and repeats STOP and binding.
    private func continueStalledGoal(_ id: SessionID) {
        sendToClaudeWhenReady(CockpitStallGuard.continuation, sessionID: id, seconds: 600)
        if let conversation = workspaceSessions.first(where: { $0.id == id })?.threadID
            .flatMap(UUID.init(uuidString:)) {
            // The minute nudge must not follow with a second push for the same silence.
            CockpitClaudeWatchdog.lastNudge[conversation] = Date()
        }
    }

    /// Through the reopen control, like the limited-goal resume: it repeats binding, draft and STOP checks.
    private func reopenStalledTile(
        _ id: SessionID, finding: CockpitStallGuard.Finding, continues: Bool,
    ) async -> String? {
        guard restorePolicy.recoversRememberedSessions,
              let session = workspaceSessions.first(where: { $0.id == id }), let thread = session.threadID,
              let request = try? SessionReopenRequest(
                  id: CockpitStallGuard.reopenID(finding.key), sessionID: id.rawValue.uuidString,
                  accountID: session.accountID.rawValue.uuidString, expectedThreadID: thread,
                  expectedWorkingDirectory: session.path, origin: .app,
              ) else { return nil }
        let inbox = SessionReopenInbox(inbox: .standard)
        let receipt = try? await Task.detached(priority: .utility) { try inbox.submit(request) }.value
        guard let receipt, receipt.phase == .queued else { return nil }
        if continues {
            sendToClaudeWhenReady(CockpitStallGuard.continuation, sessionID: id, seconds: 600)
        }
        return receipt.phase.rawValue
    }
}

extension CockpitStallGuard {
    static let continuation = "[Cockpit-Wächter] Deine Sitzung stand mit offenem Ziel über eine Stunde still. "
        + "Stand kurz prüfen (Arbeitsverzeichnis, Git, Hintergrundaufgaben), dann am Ziel weiterarbeiten; "
        + "ist es blockiert, den Blocker einmal deinem Lead melden."

    /// One reopen request per stall episode: the reopen inbox keeps its receipt under this ID.
    static func reopenID(_ key: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(("stall-guard/v1|" + key).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        )).uuidString
    }
}
