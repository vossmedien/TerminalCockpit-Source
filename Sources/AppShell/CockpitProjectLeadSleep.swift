import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionFeature

/// Project leads run on events (user decision 19.10.2026): a report, note, question or new order
/// wakes the lead, it takes a short turn and goes back to sleep through the existing stage 3 path.
/// Waiting itself — a `sleep`/`until` poll loop, running workers that will report anyway — is no duty.
enum CockpitLeadSleepSettings {
    static let quietKey = "cockpit.sessions.lead-sleep-quiet-minutes"
    static let defaultQuietMinutes = 10
    static let acceptedQuiet = 2 ... 240
    /// Events for a sleeping lead are gathered this long into one wake; user input wakes at once.
    static let batchKey = "cockpit.sessions.lead-wake-batch-seconds"
    static let defaultBatchSeconds = 90
    static let acceptedBatch = 0 ... 900
    /// Rule (a) of the first request: keep a lead awake while its own workers run. Off since the
    /// strictly event-driven decision; their reports wake the lead.
    static let awakeWithWorkersKey = "cockpit.sessions.lead-awake-with-workers"

    static func quietPeriod(_ defaults: UserDefaults = .cockpit) -> TimeInterval {
        let minutes = (defaults.object(forKey: quietKey) as? Int).flatMap { acceptedQuiet.contains($0) ? $0 : nil }
        return TimeInterval((minutes ?? defaultQuietMinutes) * 60)
    }

    static func batchWindow(_ defaults: UserDefaults = .cockpit) -> TimeInterval {
        let seconds = (defaults.object(forKey: batchKey) as? Int).flatMap { acceptedBatch.contains($0) ? $0 : nil }
        return TimeInterval(seconds ?? defaultBatchSeconds)
    }

    static func staysAwakeWithWorkers(_ defaults: UserDefaults = .cockpit) -> Bool {
        defaults.bool(forKey: awakeWithWorkersKey)
    }
}

/// One wake per sleeping lead and window. The first event opens the window; every delivery path asks
/// the same window, so reports, notes and notices arriving within it share one resume. The items
/// themselves stay in their own durable queues and are each delivered and acknowledged once.
@MainActor
enum CockpitLeadWakeBatch {
    private static var openedAt: [SessionID: Date] = [:]
    /// Sessions of each project seen by the last pass; nil until the first pass after launch.
    static var knownSessions: [ProjectID: Set<SessionID>]?
    /// Sleeping leads whose project gained a session; kept until the lead runs again.
    static var projectWakes = Set<SessionID>()

    static func isDue(_ id: SessionID, urgent: Bool, window: TimeInterval, now: Date = Date()) -> Bool {
        if urgent || window <= 0 {
            return true
        }
        let opened = openedAt[id] ?? now
        openedAt[id] = opened
        return now.timeIntervalSince(opened) >= window
    }

    /// The lead runs again (or no longer sleeps): the next event opens a new window.
    static func close(_ id: SessionID) {
        openedAt[id] = nil
        projectWakes.remove(id)
    }

    static func reset() {
        openedAt = [:]
        knownSessions = nil
        projectWakes = []
    }
}

extension CockpitRootView {
    func isBoundProjectLead(_ session: WorkspaceSession) -> Bool {
        if case .lead = orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) {
            return true
        }
        return false
    }

    /// The rest interval of this session: the shorter lead interval for a bound project lead.
    func sleepQuietPeriod(for session: WorkspaceSession) -> TimeInterval {
        CockpitAgentProcessCeiling.shared.quietPeriod(
            isBoundProjectLead(session) ? CockpitLeadSleepSettings.quietPeriod() : CockpitInactiveSessionDeactivator
                .quietPeriod,
        )
    }

    /// An unresolved binding fails closed. A bound lead keeps duty only under rule (a), while a worker it
    /// delegated has not reported. Undelivered inputs, questions and the lead's own turn stay separate fences.
    func leadSleepDuty(_ session: WorkspaceSession) -> Bool {
        switch orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) {
        case .nonLead: false
        case .lead: CockpitLeadSleepSettings.staysAwakeWithWorkers()
            && CockpitWorkerLinks.shared.links.values.contains { $0.parent == session.id && !$0.reported }
        case .unresolved, nil: true
        }
    }

    /// A lead whose only running background work waits rests; workers it awaits report on their own.
    func leadRestStatus(
        _ session: WorkspaceSession, status: SessionStatus, signals: SessionStatus.Signals?,
    ) -> SessionStatus {
        guard case .background = status, isBoundProjectLead(session), let signals else { return status }
        let running = backgroundWork(for: session.id)?.running ?? []
        return Self.leadRests(
            signals, running: running, awaitsWorkers: CockpitLeadSleepSettings.staysAwakeWithWorkers(),
        ) ? .ready : status
    }

    static func leadRests(
        _ signals: SessionStatus.Signals, running: [SessionBackgroundWork.Item], awaitsWorkers: Bool,
    ) -> Bool {
        [.background, .idle].contains(signals.activity) && signals.activeSubagents == 0
            && !signals.hasOpenQuestion && !signals.workUnknown
            && (!awaitsWorkers || signals.activeWorkers == 0) && running.allSatisfy(\.isWaitLoop)
    }

    func isSleepingProjectLead(_ id: SessionID) -> Bool {
        CockpitResourceComposition.shared.wakesForInput(id) && isProjectLeadTile(id)
    }

    /// Holds a non-urgent event for a sleeping lead until its window closes. Returns true while held.
    func holdsLeadWake(_ id: SessionID, urgent: Bool) -> Bool {
        guard isSleepingProjectLead(id) else { return false }
        return !CockpitLeadWakeBatch.isDue(id, urgent: urgent, window: CockpitLeadSleepSettings.batchWindow())
    }

    /// Wake first, deliver after: delivery paths that refuse a stopped target call this and retry on
    /// their next pass. Batched like the queue; true while the target sleeps or wakes.
    @discardableResult
    func wakeSleepingTargetForDelivery(_ id: SessionID, urgent: Bool = false) -> Bool {
        guard !isReportedBoardIntake(id) else { return false }
        let resources = CockpitResourceComposition.shared
        guard runtimeStore.runtime(for: id)?.lifecycle.isRunning != true,
              resources.wakesForInput(id) || resources.isResuming(id) else { return false }
        if !holdsLeadWake(id, urgent: urgent) {
            wakeSleepingSession(id, trigger: .delivery)
        }
        return true
    }

    /// Wakes a sleeping target and waits for its resume, for a caller that must deliver right after.
    /// `explicit`: a command addressed to exactly this session (Goal) also resumes a stranded sleep,
    /// as an explicit reopen would. Ceiling: a resume already under way is awaited by polling for at
    /// most 30 s; the upgrade is a shared resume task per original.
    func wakeSleepingSessionNow(_ id: SessionID, explicit: Bool = false) async -> Bool {
        guard !isReportedBoardIntake(id) else { return false }
        let resources = CockpitResourceComposition.shared
        if let wake = startSleepWake(id, trigger: .delivery) {
            await wake.value
        } else if explicit, resources.sleeps[id]?.isStranded == true, !resources.isResuming(id),
                  let session = workspaceSessions.first(where: { $0.id == id }) {
            do {
                try await resumeResourceSession(session, focusAfterRestore: false) {
                    if isReportedBoardIntake(id) {
                        throw CancellationError()
                    }
                }
            } catch { CockpitResourceSleepLog.failure(id, stage: "wake-explicit", error) }
        }
        for _ in 0 ..< 60 where resources.isResuming(id) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        return runtimeStore.runtime(for: id)?.lifecycle.isRunning == true
    }

    /// A stopped original whose sleep record can resume wakes for an input addressed to it.
    static func wakesForInput(_ record: SessionSleepRecord?, running: Bool) -> Bool {
        !running && record?.isResumable == true
    }

    /// Rule (c): a new session in a sleeping lead's project wakes the lead. The first pass after a
    /// launch only learns the sessions, so an app restart wakes nobody.
    func wakeLeadsForNewProjectSessions() {
        // Before the workspace is loaded every session would look new.
        guard didBootstrapWorkspace, isPrimaryWindow else { return }
        let current = Dictionary(grouping: workspaceSessions, by: \.projectID).mapValues { Set($0.map(\.id)) }
        defer { CockpitLeadWakeBatch.knownSessions = current }
        if let known = CockpitLeadWakeBatch.knownSessions {
            for binding in orchestration?.state.settings.projectLeads ?? []
                where isSleepingProjectLead(binding.sessionID) {
                let added = (current[binding.projectID] ?? []).subtracting(known[binding.projectID] ?? [])
                if !added.subtracting([binding.sessionID]).isEmpty {
                    CockpitLeadWakeBatch.projectWakes.insert(binding.sessionID)
                }
            }
        }
        // A lead that runs again starts its next batch fresh, whatever path woke it.
        for binding in orchestration?.state.settings.projectLeads ?? []
            where runtimeStore.runtime(for: binding.sessionID)?.lifecycle.isRunning == true {
            CockpitLeadWakeBatch.close(binding.sessionID)
        }
        for lead in CockpitLeadWakeBatch.projectWakes {
            if isSleepingProjectLead(lead) {
                wakeSleepingTargetForDelivery(lead)
            } else {
                CockpitLeadWakeBatch.close(lead)
            }
        }
    }

    /// The lead's state from the Cockpit's receipts, printed once by the hook when the woken Claude
    /// lead resumes. Codex leads resume their native thread without a hook and get no extra text.
    func writeLeadWakeContext(_ session: WorkspaceSession) async {
        guard session.isClaudeSession, isProjectLeadTile(session.id) else { return }
        let delegations = leadDelegationTitles(session.id)
        let inbox = DelegationInbox.standard
        let tile = session.id.rawValue
        await Task.detached(priority: .utility) {
            guard let observation = try? await inbox.completionObservation() else {
                ClaudeCompactionContext.removeWake(forTile: tile)
                return
            }
            let text = LeadStateDigest.render(
                lead: session.id, delegations: delegations, observation: observation,
                limit: ClaudeCompactionContext.byteLimit, occasion: .wake,
            )
            ClaudeCompactionContext.writeWake(text, forTile: tile)
        }.value
    }

    /// The note the orchestrator's answer carries when its message woke the project's lead.
    func leadWakeNotice(projectID: ProjectID) -> String {
        guard let lead = orchestration?.projectLead(for: projectID), isSleepingProjectLead(lead.sessionID)
        else { return "" }
        return " Der Lead schlief und wird jetzt geweckt; die Nachricht folgt genau einmal."
    }
}

extension CockpitRootView {
    /// Intake needs no code acceptance. Its durable report includes the result for the board and lead.
    func closeReportedBoardIntakes() async {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitRunningSessionMemory.isTerminating,
              let observation = CockpitLeadHandbackObservation.snapshot else { return }
        for id in Set(observation.reportedReceipts.compactMap(CockpitBoardIntakeRun.reportedSession)) {
            guard let session = workspaceSessions.first(where: { $0.id == id }),
                  reportedBoardIntakeMayClose(session) else { continue }
            do {
                try await CockpitTypingLock.tryRun(id) {
                    try await closeSessionTile(
                        session, automatic: true, reason: "Board-Eingang berichtet",
                        stillAllowed: { reportedBoardIntakeMayClose(session) },
                    )
                }
                CockpitOrchestrationLog.logger.notice(
                    "reported board intake \(id.rawValue.uuidString, privacy: .public) closed",
                )
            } catch is CancellationError {
                continue
            } catch is CockpitTypingBusy {
                continue
            } catch {
                CockpitResourceSleepLog.failure(id, stage: "close-board-intake", error)
            }
        }
    }

    /// Only a resting tile closes: closing ends its CLI, so a turn the user started after a manual reopen,
    /// a queued or unconfirmed delivery and an open question keep it, as for every finished worker.
    private func reportedBoardIntakeMayClose(_ session: WorkspaceSession) -> Bool {
        let id = session.id
        let reportedAt = CockpitLeadHandbackObservation.snapshot?.reportedReceipts
            .first { CockpitBoardIntakeRun.reportedSession($0) == id }?.report?.reportedAt
        return workspaceTiles.isVisible(id) && isReportedBoardIntake(id)
            && CockpitUnansweredWorkers.rests(sessionStatus(for: session)) && !waitsForUser(id)
            && CockpitFinishedWorkerClosure.protectedInputHold(
                session, stopped: CockpitGlobalStopPolicy.shared.isStopped, scopeStopped: scopeStopped(session),
                userPaused: userPausedGoal(session), queuedInputs: CockpitWorkerLinks.shared.queuedInputs[id],
                receipts: NativeInstructionJournal.shared.records.values.map(\.receipt), reportedAt: reportedAt,
            ) == nil
            && workspaceSessions.contains { RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(session) }
            && !tileHoldsUserFocus(id) && !CockpitRuntimeSwitchTransactions.held.contains(id)
            && !CockpitRestoreInFlight.sessions.contains(id) && !CockpitResourceComposition.shared.isResuming(id)
            && workerInputHold(id) == nil
    }
}
