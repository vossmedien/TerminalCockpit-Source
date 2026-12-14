import CockpitInboxFeature
import CoreDomain
import Foundation

/// A worker whose delegation is over (reported and accepted, or reported as cancelled, failed or timed
/// out) needs no process. Its tile stays as history and closes by the existing rules; only its CLI and
/// that CLI's MCP children end, and reopening the tile resumes the conversation. Before 16.11.2026 the
/// process lived as long as the tile, and the tile waited for Git integration or a lead decision that an
/// aborted worker never gets: 97 cancelled, 16 failed and 3 timed-out links kept their CLI with its MCP
/// servers, and the development Mac ran at load 300 with 79 Claude CLIs.
enum CockpitReleasedWorkers {
    /// The lead's time to answer a report, as for the acceptance by integration.
    static let grace: TimeInterval = CockpitWorkerRetirement.acceptanceGrace
    /// Stops per housekeeping pass; a backlog clears over the next passes.
    static let batchLimit = 3

    /// Reported and accepted, or reported with an outcome that leaves nothing to do.
    static func isReleased(_ link: WorkerLink, accepted: Bool) -> Bool {
        guard link.reported, let outcome = link.outcome else { return false }
        return outcome != .success || accepted || link.accepted == true
    }

    /// The grace runs from the report; a later user input (key, own turn or delivery) restarts it.
    static func isDue(
        _ link: WorkerLink, accepted: Bool, leadDecision: String?, lastActivity: Date?, now: Date,
    ) -> Bool {
        guard isReleased(link, accepted: accepted), changeRequestHold(link, leadDecision: leadDecision) == nil,
              let reportedAt = link.reportedAt else { return false }
        return now.timeIntervalSince(max(reportedAt, lastActivity ?? .distantPast)) >= grace
    }

    /// The lead's change request keeps the process only after a successful report: that worker corrects
    /// its work. A cancelled, failed or timed-out report ends the delegation, and the lead decides each
    /// of them "changesRequested" (nothing to accept): the decision held all ten cancelled workers' CLIs
    /// at candidate 1955, unlogged (18.11.2026). Their follow-up is a new delegation or the reopened tile.
    static func changeRequestHold(_ link: WorkerLink, leadDecision: String?) -> String? {
        link.outcome == .success && leadDecision == "changesRequested" ? "Lead verlangt Änderungen" : nil
    }

    /// A Claude turn its account limit interrupted goes on by itself at the reset ("continuing automatically
    /// at …"): stopping the CLI left worker 6019AF lying after its 11:10 reset (TC#117, 17.11.2026). The
    /// limit counts only until its reset, so a CLI that does not go on is released after it.
    static func limitHold(claude: Bool, limited: Bool) -> String? {
        claude && limited ? "wartet auf das Kontolimit und setzt am Reset selbst fort" : nil
    }

    /// Native acceptance can precede the activity monitor's next snapshot. Keep the user's delivered
    /// input protected in that interval, without letting peer notes restart the release grace.
    static func userDeliveryAt(_ record: NativeInstructionRecord, for id: SessionID) -> Date? {
        guard record.receipt.target.sessionID == id,
              record.senderIdentifier == SessionInputSender.user.rawValue,
              [.accepted, .resultSubmitted, .verified].contains(record.receipt.phase) else { return nil }
        return record.receipt.updatedAt
    }

    /// The grace still running, or the missing report time; nil once the worker is due.
    static func graceHold(
        _ link: WorkerLink, accepted: Bool, leadDecision: String?, lastActivity: Date?, now: Date,
    ) -> String? {
        guard let reportedAt = link.reportedAt else { return "Berichtszeit fehlt" }
        let until = max(reportedAt, lastActivity ?? .distantPast).addingTimeInterval(grace)
        return isDue(link, accepted: accepted, leadDecision: leadDecision, lastActivity: lastActivity, now: now)
            ? nil : "Freigabefrist bis \(until.ISO8601Format())"
    }

    /// The reason a due worker keeps its process, logged per tile when it changes and again each hour: without
    /// it a held cancelled worker was indistinguishable from a missed one (17.11.2026). Once per run was not
    /// enough: the system log keeps a few hours, and two accepted workers of build 2011 held their CLIs for
    /// ten hours with no reason left to read (TC#113).
    @MainActor static var loggedHolds: [SessionID: String] = [:]
    @MainActor static var loggedHoldAt: [SessionID: Date] = [:]
    static let holdLogRepeat: TimeInterval = 60 * 60

    @MainActor static func noteHold(_ id: SessionID, link: WorkerLink, reason: String, now: Date = Date()) {
        noteHold(id, delegation: link.delegationID, outcome: link.outcome?.rawValue ?? "-", reason: reason, now: now)
    }

    /// The same line for an external agent's worker, which has no link: only its receipt names the outcome.
    @MainActor static func noteHold(
        _ id: SessionID, delegation: String, outcome: String, reason: String, now: Date = Date(),
    ) {
        guard loggedHolds[id] != reason
            || now.timeIntervalSince(loggedHoldAt[id] ?? .distantPast) >= holdLogRepeat else { return }
        loggedHolds[id] = reason
        loggedHoldAt[id] = now
        CockpitOrchestrationLog.logger.notice("""
        released worker \(id.rawValue.uuidString, privacy: .public) kept (delegation \(
            delegation,
            privacy: .public,
        ), outcome \(outcome, privacy: .public)): \(reason, privacy: .public)
        """)
    }
}

extension CockpitRootView {
    /// Housekeeping step: ends the processes of released workers, keeps their tiles. Unlike the idle
    /// sleep it ignores the deactivation switch: a finished delegation needs no process (user, 16.11.2026).
    func stopReleasedWorkerProcesses(now: Date = Date()) async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              !CockpitGlobalStopPolicy.shared.isStopped else { return }
        let linked = Set(workspaceSessions.map(\.id))
        CockpitReleasedWorkers.loggedHolds = CockpitReleasedWorkers.loggedHolds.filter { linked.contains($0.key) }
        CockpitReleasedWorkers.loggedHoldAt = CockpitReleasedWorkers.loggedHoldAt.filter { linked.contains($0.key) }
        dropDeliveredUnsentMessages()
        await adoptRecordedAcceptances()
        var candidates: [(WorkspaceSession, WorkerLink)] = []
        var detached: [WorkspaceSession] = []
        for session in workspaceSessions {
            // Unreleased links (open or unaccepted success) are not candidates and stay silent.
            guard let link = CockpitWorkerLinks.shared.links[session.id],
                  CockpitReleasedWorkers.isReleased(link, accepted: releasedWorkerAccepted(session, link: link))
            else { continue }
            // No running runtime: the PTY host may still hold the CLI of a tile whose restore failed.
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
                if workspaceTiles.isVisible(session.id) {
                    detached.append(session)
                }
                continue
            }
            // Explain exclusions before the stop guards too: previously these tiles vanished silently.
            if let reason = CockpitReleasedWorkers.graceHold(
                link, accepted: releasedWorkerAccepted(session, link: link), leadDecision: nil,
                lastActivity: releasedWorkerUserInput(session.id), now: now,
            ) {
                CockpitReleasedWorkers.noteHold(session.id, link: link, reason: reason)
                continue
            }
            candidates.append((session, link))
        }
        var stopped = await stopReleasedExternalWorkers(now: now)
        stopped += await stopReleasedDetachedWorkers(
            detached, now: now, budget: CockpitReleasedWorkers.batchLimit - stopped,
        )
        for (session, link) in candidates where stopped < CockpitReleasedWorkers.batchLimit {
            if await stopReleasedWorker(session, link: link) {
                stopped += 1
            }
        }
    }

    /// Stops one due worker's process unless a hold or the lead's change request keeps it; both are logged.
    private func stopReleasedWorker(_ session: WorkspaceSession, link: WorkerLink) async -> Bool {
        if let hold = releasedWorkerHold(session, link: link) {
            CockpitReleasedWorkers.noteHold(session.id, link: link, reason: hold)
            return false
        }
        let id = link.delegationID
        let decision = await Task.detached(priority: .utility) {
            DelegationInbox.standard.sessionReceipt(id: id)?.cost?.leadDecision
        }.value
        if let hold = CockpitReleasedWorkers.changeRequestHold(link, leadDecision: decision) {
            CockpitReleasedWorkers.noteHold(session.id, link: link, reason: hold)
            return false
        }
        // The link is read again: a follow-up delegation into the same tile replaces it.
        let stillDue: @MainActor () -> Bool = {
            guard let fresh = CockpitWorkerLinks.shared.links[session.id], fresh.delegationID == id
            else { return false }
            return CockpitReleasedWorkers.isDue(
                fresh, accepted: releasedWorkerAccepted(session, link: fresh), leadDecision: decision,
                lastActivity: releasedWorkerUserInput(session.id), now: Date(),
            )
        }
        if stillDue(), await stopIdleProcess(session, reason: "released worker", stillDue: stillDue) {
            CockpitReleasedWorkers.loggedHolds[session.id] = nil
            return true
        }
        // TC#113: a due worker that kept its CLI without any logged reason. Every exit names one.
        let reason = !stillDue() ? "nicht mehr fällig (Eingabe oder Folgeauftrag)"
            : releasedWorkerHold(session, link: CockpitWorkerLinks.shared.links[session.id])
            ?? "Prozessstopp nicht ausgeführt"
        CockpitReleasedWorkers.noteHold(session.id, link: link, reason: reason)
        return false
    }

    /// Only the user's own input restarts release grace. Delivered peer notes and automatic
    /// continuations in `sessionInputAt` must not keep an aborted worker alive indefinitely.
    func releasedWorkerUserInput(_ id: SessionID) -> Date? {
        [
            runtimeStore.runtime(for: id)?.lifecycle.lastUserKeystroke,
            ClaudeActivityMonitor.shared.userTurns[id],
            orchestration?.liveSnapshots[id]?.lastUserTurnAt,
            NativeInstructionJournal.shared.records.values.compactMap {
                CockpitReleasedWorkers.userDeliveryAt($0, for: id)
            }.max(),
        ].compactMap(\.self).max()
    }

    /// The lead's recorded decision per released worker tile, read off the main actor.
    func releasedLeadDecisions(_ sessions: [WorkspaceSession]) async -> [SessionID: String] {
        let ids = sessions.compactMap { session in
            CockpitWorkerLinks.shared.links[session.id].map { (session.id, $0.delegationID) }
        }
        guard !ids.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            ids.reduce(into: [SessionID: String]()) { result, pair in
                result[pair.0] = DelegationInbox.standard.sessionReceipt(id: pair.1)?.cost?.leadDecision
            }
        }.value
    }

    func releasedWorkerAccepted(_ session: WorkspaceSession, link: WorkerLink) -> Bool {
        link.accepted == true
            || CockpitFinishedWorkerClosure.acceptedPresentation(session)?.delegationID == link.delegationID
    }

    /// The first reason the process stays; nil when nothing needs it. Leads, working, waiting or
    /// focused tiles, open input, questions and own open workers always keep it. `detached`: the tile
    /// runs nothing and only its PTY-hosted CLI is left, so the screen and status checks do not apply.
    func releasedWorkerHold(
        _ session: WorkspaceSession, link: WorkerLink?, holdingTypingLock: Bool = false, detached: Bool = false,
    ) -> String? {
        if let hold = CockpitFinishedWorkerClosure.protectedInputHold(
            session, stopped: CockpitGlobalStopPolicy.shared.isStopped, scopeStopped: scopeStopped(session),
            userPaused: userPausedGoal(session), queuedInputs: CockpitWorkerLinks.shared.queuedInputs[session.id],
            receipts: NativeInstructionJournal.shared.records.values.map(\.receipt),
        ) {
            return hold
        }
        if let hold = acceptanceFollowUpHold(session) {
            return hold
        }
        if let hold = CockpitReleasedWorkers.limitHold(
            claude: session.isClaudeSession, limited: ClaudeActivityMonitor.shared.limited.contains(session.id),
        ) {
            return hold
        }
        let tileHold = detached ? detachedTileHold(session, holdingTypingLock: holdingTypingLock)
            : deactivationHold(
                session, holdingTypingLock: holdingTypingLock, requiresRunningProcess: true, includesClaude: true,
                requiresVisibleTile: false,
            )
        if let tileHold {
            return "Kachel arbeitet, wartet oder hat offene Eingabe (\(tileHold))"
        }
        if let hold = unsentInputHold(session) {
            return hold
        }
        if tileHoldsUserFocus(session.id) {
            return "Kachel ist ausgewählt oder fokussiert"
        }
        if isReopenedProcessProtected(session, link: link) {
            return "vom Nutzer wieder geöffnet"
        }
        if CockpitFinishedWorkerClosure.hasOpenChildren(session.id, links: CockpitWorkerLinks.shared.links)
            || CockpitWorkerLinks.shared.approvals.contains(where: { $0.requester == session.id }) {
            return "eigene Worker oder Freigaben sind noch offen"
        }
        return nil
    }

    /// Input the screen check cannot see: a Cockpit message not yet sent, and OpenCode, whose input line
    /// `ClaudeInputBox` does not read. A key typed there after the last delivered input or user turn may
    /// be an unsent draft, so the process stays until a turn or a delivery follows.
    private func unsentInputHold(_ session: WorkspaceSession) -> String? {
        if let hold = unsentMessageHold(session.id) {
            return hold
        }
        guard session.isOpenCodeSession || session.isAntigravitySession,
              let key = runtimeStore.runtime(for: session.id)?.lifecycle.lastUserKeystroke else { return nil }
        let sent = [
            orchestration?.liveSnapshots[session.id]?.lastUserTurnAt,
            CockpitWorkerLinks.shared.lastInputAt[session.id],
        ]
        .compactMap(\.self).max() ?? .distantPast
        let label = session.isAntigravitySession ? "Antigravity" : "OpenCode"
        return key > sent ? "\(label)-Eingabe womöglich nicht gesendet" : nil
    }
}
