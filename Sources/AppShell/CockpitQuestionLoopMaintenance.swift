import CompanionAPI
import CoreDomain
import Foundation
import SessionInsightFeature

extension CockpitRootView {
    /// Cheap reads and records on a slower cadence than the question check itself.
    /// Each read runs in its own task: a server that never answers must not stall the loop that
    /// also resumes the coordinator and delivers questions. A read still in flight is skipped.
    /// Questions, approvals, delivery, stop control and the launch hold run every tick without a lease;
    /// the other periodic reads are leased (`leasedSlots`, TC#81).
    func runPeriodicMaintenance(tick: Int) async {
        let now = Date()
        CockpitLoopDemand.observe(now: now)
        runControlCycles()
        runQuestionSlots()
        if tick % 2 == 1 {
            // Facts-driven (plan F3 step 5): rollouts and live status lines send no event, so both keep the
            // tick cadence while a session runs; with none running they follow the facts or a 60 s net.
            let running = anySessionRunning
            factsSlot("codex-plans", active: running, net: 60) { await refreshCodexPlans() }
            factsSlot("session-runtimes", active: running, net: 60) { await refreshSessionRuntimes() }
        }
        // Paused or stalled goals emit no events; a cheap read keeps statuses current (60 s).
        if tick % 12 == 7 {
            Self.periodic("live") { await refreshLiveStatusAndPublishInsight() }
        }
        if tick % 2 == 0 {
            scheduleAutomaticProjectLeadAdoption()
            Self.controlSlot("worker-reports") { await runWorkerReportCycle() }
        }
        // The live-read tick publishes after the read; other ticks use the same single-flight slot.
        scheduleSessionInsight(tick: tick)
        await pollCoordinationMessages(tick: tick)
        CockpitQuestionLoop.runLeased(
            leasedSlots, held: CockpitLoopDemand.held(now: now), inbox: CockpitInboxSignal.revision, now: now,
        )
        runMinuteSlots(tick: tick)
        runCompanionSlots()
        runLeitstandSlot()
    }

    /// Exempt from leases (TC#81): what the user must answer reaches Mac and iPhone within one tick, also from
    /// a hidden tile with the window minimized. Claude's questions and permission prompts are read every tick
    /// (off the main thread, `ClaudeActivityMonitor.refresh`); a changed result goes to the question center
    /// at once instead of at the next tick. Publishing waits for iCloud: in its own slot a slow upload cannot
    /// freeze the reading of Claude's questions, which the Mac's own notifications depend on. Both publish what
    /// the question center holds: the tick's question pass and the Claude slot refreshed it just before.
    private func runQuestionSlots() {
        Self.periodic("claude") {
            let before = ClaudeQuestionSignal.current
            await refreshClaudeActivity()
            guard ClaudeQuestionSignal.current != before else { return }
            refreshQuestionCenter()
            publishCompanionQuestions()
        }
        if CockpitCompanion.shared.level != .off,
           CockpitCompanionQuestionThrottle.shouldPublish(questions: questionCenter.questions, now: Date()) {
            publishCompanionQuestions()
        }
    }

    private func publishCompanionQuestions() {
        guard CockpitCompanion.shared.level != .off else { return }
        Self.periodic("companion-questions") { await publishQuestionsToCompanion(refreshing: false) }
    }

    /// Periodic reads without an event source, each with the areas that need its result (TC#81). With a lease
    /// held the slot keeps its cadence, without one it runs every 60 s; after a run it rests at least four
    /// times that run's duration. Cadences are the former tick cadences.
    var leasedSlots: [CockpitQuestionLoop.LeasedSlot] {
        typealias Slot = CockpitQuestionLoop.LeasedSlot
        return [
            // The coordinator's response store has no change event; responses come from working sessions.
            Slot("responses", every: 15, while: [.workingSession]) { await orchestration?.refreshResponses() },
            // A failed remote and supervision drift are runtime state, not inbox files.
            Slot("remote-recovery", every: 10, while: [.workingSession, .visible]) {
                await queueFailedRemoteRecovery()
            },
            Slot("supervision", every: 10, while: [.workingSession]) { await reconcileSupervision() },
            // Besides the inbox it drives deferred-delegation deadlines, the tile housekeeping (plan F3 step 6),
            // the Codex trust prompt and CLI updates, none of them file events; an inbox change wakes it.
            Slot("delegations", every: 10, while: [.workingSession, .openReceipt], wakesOnInbox: true) {
                await runDelegationCycle()
            },
            // The PTY host sends no event when a process this run has not attached ends; its key decides
            // between "not connected" and "stopped" on screen. Forced: the read's own throttle would skip it.
            Slot("host-keys", every: 30, while: [.visible]) {
                CockpitWriterClaimObservation.refreshHostKeys(force: true)
            },
            // Visible native goals are read from the sessions, which push no change.
            Slot("native-goals", every: 30, while: [.visible]) { await captureVisibleNativeGoals() },
            // Quotas and resets send no events.
            Slot("usage", every: 30, while: [.visible, .workingSession]) { await refreshSessionUsage() },
            // A runtime 429 is read where the turn runs, then decided by the limit-switch cycle.
            Slot("opencode-turn-limits", every: 30, while: [.workingSession]) { await readOpenCodeTurnLimits() },
            Slot("limit-switch", every: 30, while: [.workingSession]) { await runLimitSwitchCycle() },
            // A goal held by a limit waits for a reset or switch, and a closed tile's stop lock for nothing: no
            // event marks either, and no session may be working then (TC#117).
            Slot("limited-goals", every: 30, while: [.workingSession, .visible]) { await runLimitedWorkUpkeep() },
            // Runtime journals are files outside the inbox folder, written by working sessions.
            Slot("runtime-journals", every: 30, while: [.workingSession]) { await captureRuntimeJournals() },
            // A stalled goal is a deadline without a file event; lead, coordinator and user are reached within
            // minutes. A 30 s cadence keeps idle CPU low without delaying multi-minute stall escalations.
            Slot("stalled-goals", every: 30, while: [.workingSession, .visible]) { await escalateStalledGoals() },
        ]
    }

    private func runMinuteSlots(tick: Int) {
        if tick % 12 == 11 {
            // Periodic (60 s): an automatic pause ends by time or quota, without an event.
            Self.periodic("resume") { await resumeAutomaticallyPausedOrchestration() }
        }
        if tick % 12 == 3 || tick == 1 {
            // Periodic (60 s): GitHub sends no push without a webhook and GraphQL has no conditional request;
            // the slot publishes only a real change and does nothing until a valid board.json exists.
            Self.periodic("board") { await runBoardSlot() }
        }
        if tick % 12 == 7 {
            // Periodic (60 s): the release helper delivers in its own process and sends the app no event;
            // the full worktree reconcile inside runs every 30 min (`CockpitWorktreeRetirementState`).
            Self.periodic("worktree-retirement") { await runWorktreeRetirementSlot() }
        }
        if tick % 12 == 9 {
            // Periodic (60 s): file edits and silence send no event; the stall sweep itself runs hourly.
            Self.periodic("watchdog") { await runWatchdogSlot() }
        }
        if tick % 120 == 0 {
            // Periodic (10 min): decoding and redacting run off the main actor (slot contract, TC#81).
            Self.periodic("voice-ledger-privacy") { await VoiceDispatchLedgerPrivacy.sanitizeDetached() }
        }
    }

    private func runCompanionSlots() {
        guard CockpitCompanion.shared.level != .off else { return }
        CockpitCompanion.shared.onLaneArrival = { Task { await companionLaneArrived() } }
        // Periodic (5 s, only with the companion on): CloudKit offers no push here (ADR 0043 P1c).
        Self.periodic("companion-heartbeat") { await publishCompanionHeartbeat() }
        Self.periodic("companion-bindings") { await refreshCompanionBindings() }
        // The full snapshot every tick only while the phone is present or a command is recent, else every
        // 15 s; a changed stop, pause or reserve gate builds it at once (TC#81 E5f, lead decision 13.11.2026).
        // History and queued instructions stay on every tick; only the snapshot and mirror follow the cadence.
        let now = Date(), gates = companionSnapshotGates()
        let mirrors = CockpitCompanionSnapshotCadence.isDue(
            gates: gates, fast: CockpitCompanionReceivePacer.shared.pace(at: now) == .fast, now: now,
        )
        if Self.periodic("companion", { await companionTick(mirroring: mirrors) }), mirrors {
            CockpitCompanionSnapshotCadence.noteScheduled(gates: gates, at: now)
        }
        // The iPhone's words do not wait for a pause in scrolling, the snapshot or the mirror. While the
        // phone is in front or a command just came, the pacer reads every second instead (TC#59).
        guard !CockpitCompanionReceivePacer.shared.isRunningFast else { return }
        CockpitQuestionLoop.runDetached("companion-receive") { await companionReceive() }
    }

    /// Checked every tick, each in its own slot; a control slot runs only when it is due
    /// (`CockpitControlSlots`: inbox change, unfinished receipt or the 60 s safety net). Exempt from leases:
    /// stop control and the launch hold among them keep this cadence whatever the window shows (AC-S5).
    private func runControlCycles() {
        Self.controlSlot("bulk-goal-resume-control") { await runBulkGoalResumeCycle() }
        Self.controlSlot("session-reopen-control") { await runSessionReopenControlCycle() }
        Self.controlSlot("session-stop-control") { await runSessionStopControlCycle() }
        // Under the launch hold it reports unfinished work, so it keeps the tick cadence there (AC-S5).
        Self.controlSlot("launch-hold-control") { await runLaunchHoldControlCycle() }
        Self.controlSlot("session-project-move") { await runSessionProjectMoveControlCycle() }
        Self.controlSlot("project-update-control") { await runProjectUpdateCycle() }
        Self.controlSlot("workflow-task-control") { await runWorkflowTaskControlCycle() }
        Self.controlSlot("workflow-orphan-control") { await runWorkflowOrphanControlCycle() }
        Self.controlSlot("wait-for-control") { await runWaitConditionCycle() }
    }

    private func refreshLiveStatusAndPublishInsight() async {
        await orchestration?.refreshLiveStatuses()
        scheduleSessionInsight(force: true)
    }

    /// Facts-driven (plan F3 step 5): insight follows session state, so it runs after a facts, lifecycle or
    /// inbox change and at the latest after `SessionInsightSnapshot.rewriteInterval` (60 s), which keeps the
    /// snapshot `freshness: current` for readers. `force`: a live-status read just changed its inputs.
    func scheduleSessionInsight(tick: Int? = nil, force: Bool = false) {
        guard tick.map({ $0 % 12 == 7 }) != true else { return }
        let work: @MainActor () async -> Void = {
            CockpitLoopSlotWatchdog.step("publishSessionInsight")
            await publishSessionInsight()
            CockpitLoopSlotWatchdog.step("deliverSessionNotes")
            await deliverSessionNotes()
        }
        if force {
            if Self.periodic("session-insight", work) {
                markFactsSlot("session-insight", watchesInbox: true)
            }
        } else {
            factsSlot("session-insight", net: SessionInsightSnapshot.rewriteInterval, watchesInbox: true, work)
        }
    }

    private func pollCoordinationMessages(tick: Int) async {
        if tick % 6 == 2 {
            recordActiveTurns()
            await CockpitLoopTurns.next()
        }
        // Delivery and late acknowledgements progress even while planning awaits a worker.
        // Queue and journal retain their per-intent in-flight and retry guards.
        deliverQueuedInputs()
        await CockpitLoopTurns.next()
        Self.controlSlot("direct-project-create") { await runDirectProjectCreateCycle() }
        Self.controlSlot("project-lead-campaign") { await runProjectLeadCampaignCycle() }
        // Direct account/model controls must not wait for a delegation's planning or worker reply.
        Self.controlSlot("runtime-switch-control") { await runRuntimeSwitchRequests() }
        Self.controlSlot("orchestrator-message-receipts") { await pollOrchestratorMessageReceipts() }
    }
}

extension CockpitRootView {
    /// A periodic upkeep slot: it waits for a pause in scrolling before it starts.
    @discardableResult
    static func periodic(_ name: String, _ work: @escaping @MainActor () async -> Void) -> Bool {
        CockpitQuestionLoop.runDetached(name, defersToInteraction: true, work)
    }

    /// An inbox-driven upkeep slot: like `periodic`, but only when `CockpitControlSlots` finds it due.
    /// `work` returns whether unfinished work of its kind remains (plan F3, step 2).
    static func controlSlot(_ name: String, _ work: @escaping @MainActor () async -> Bool) {
        CockpitControlSlots.run(name, defersToInteraction: true, work)
    }
}

extension CockpitRootView {
    /// What decides which capabilities the iPhone may see: stops, pause, reserves and the access level.
    func companionSnapshotGates() -> CockpitCompanionSnapshotCadence.Gates {
        let latch = CockpitScopeStopLatch.shared
        return .init(
            globalStopped: CockpitGlobalStopPolicy.shared.isStopped
                || CockpitGlobalStopPolicy.shared.workPermit() == nil,
            scopeStops: latch.state, scopeStopsUnreadable: latch.loadFailed,
            coordinator: orchestration.map { [$0.state.settings.enabled, $0.isPaused] } ?? [],
            blockedAccounts: Set(CockpitAccountWorkReserve.shared.blocked.keys),
            level: CockpitCompanion.shared.level,
        )
    }
}

/// When the companion's full snapshot is due (TC#81 E5f). The questions keep their own slot every tick.
@MainActor
enum CockpitCompanionSnapshotCadence {
    struct Gates: Equatable {
        let globalStopped: Bool
        let scopeStops: CockpitScopeStopLatch.State
        let scopeStopsUnreadable: Bool
        let coordinator: [Bool]
        let blockedAccounts: Set<AccountID>
        let level: CompanionAccessLevel
    }

    static let restInterval: TimeInterval = 15
    private(set) static var last: (at: Date, gates: Gates)?

    /// Due every tick while `fast`, after a gate change, after `restInterval` or with a clock set back.
    static func isDue(gates: Gates, fast: Bool, now: Date) -> Bool {
        guard !fast, let last, last.gates == gates, now >= last.at else { return true }
        return now.timeIntervalSince(last.at) >= restInterval
    }

    static func noteScheduled(gates: Gates, at now: Date) {
        last = (now, gates)
    }

    static func reset() {
        last = nil
    }
}

@MainActor
private enum CockpitCompanionQuestionThrottle {
    private static var lastSignature: [String]?
    private static var lastPublishedAt: Date?
    private static let safetyNet: TimeInterval = 30

    static func shouldPublish(questions: [CockpitQuestion], now: Date) -> Bool {
        let signature = questions.map {
            "\($0.id):\($0.askedAt?.timeIntervalSince1970 ?? 0):\($0.question):\($0.choices.count)"
        }
        if signature != lastSignature || lastPublishedAt.map({ now.timeIntervalSince($0) >= safetyNet }) ?? true {
            lastSignature = signature
            lastPublishedAt = now
            return true
        }
        return false
    }
}
