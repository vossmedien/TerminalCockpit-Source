import CockpitInboxFeature
import Foundation

extension CockpitRootView {
    /// `launch-hold` (TerminalCockpitMemoryServer CLI): publishes the hold's state and consumes release requests.
    /// Deliberately
    /// not guarded by `holdsAutomaticWork`: releasing the hold is what this slot is for.
    /// Returns true while the hold stands, so its slot keeps the tick cadence and publishes a UI release.
    @discardableResult
    func runLaunchHoldControlCycle(store: LaunchHoldInbox = LaunchHoldInbox(inbox: .standard)) async -> Bool {
        guard isPrimaryWindow else { return true }
        let queued = await (try? Task.detached(priority: .utility) { try store.pending() }.value) ?? []
        for receipt in queued {
            // The receipt is written before the effect: a failed write (busy lock) leaves the request
            // queued and the hold untouched for the next tick; an applied one is never re-judged.
            let rejection = launchHoldRejection(receipt.request)
            do {
                try store.resolve(id: receipt.request.id, applied: rejection == nil, reason: rejection)
            } catch {
                CockpitOrchestrationLog.logger.error("launch-hold receipt write failed; retried next tick")
                continue
            }
            if rejection == nil {
                performLaunchHoldRelease(receipt.request.mode)
            }
        }
        if recoveryDecisionGate.holdsAutomaticWork {
            // A first brief the last run did not type waits behind this hold; its receipt says so.
            let launchedAt = recoveryDecisionGate.createdAt
            for record in NativeInstructionJournal.shared.waitingRecords() {
                CockpitFirstBriefWait.disconnected(record, launchedAt: launchedAt, inbox: store.inbox)
            }
        }
        await publishLaunchHoldStatus(store)
        return recoveryDecisionGate.holdsAutomaticWork || !queued.isEmpty
    }

    /// Why a release does not apply now, or nil. The gate decides first (`CockpitControlGate`): the
    /// helper CLI and external agents need the setting and a proof under the current token, an old
    /// file without origin never releases, and a tile has no say over the app's start. A request
    /// written before this launch never releases it: the hold asks for a decision about this start,
    /// not one left over from an earlier run. The inbox stores milliseconds, so one second of slack
    /// keeps a request from the same instant.
    func launchHoldRejection(_ request: LaunchHoldRequest) -> String? {
        do {
            guard try CockpitControlGate.admit(request) == .asOperator else { return "managed_caller" }
        } catch {
            return (error as? CockpitControlRefusal)?.code.lowercased() ?? "control_refused"
        }
        let gate = recoveryDecisionGate
        guard request.createdAt >= gate.createdAt.addingTimeInterval(-1) else { return "earlier_launch" }
        guard gate.holdsAutomaticWork else { return "not_held" }
        switch request.mode {
        case .all, .safe: return gate.requiresDecision ? nil : "wrong_state"
        case .heldWork: return gate.canReleaseHeldWork ? nil : "wrong_state"
        }
    }

    /// The existing UI release actions; `launchHoldRejection` decided they apply.
    private func performLaunchHoldRelease(_ mode: LaunchHoldMode) {
        switch mode {
        case .all: chooseAutomaticRecovery()
        case .safe: chooseSafeRecovery()
        case .heldWork: releaseHeldLaunchWork()
        }
    }

    /// Written when the state or the counted work changes (`writeStatus` skips an unchanged one).
    func publishLaunchHoldStatus(_ store: LaunchHoldInbox = LaunchHoldInbox(inbox: .standard)) async {
        guard isPrimaryWindow else { return }
        let gate = recoveryDecisionGate
        let state: LaunchHoldState = gate.requiresDecision ? .heldAwaitingDecision
            : gate.canReleaseHeldWork ? .heldSafe : .released
        let work = state == .released ? nil : gate.heldWork
        let launchedAt = gate.createdAt
        let status = LaunchHoldStatus(
            state: state, rememberedSessions: work?.rememberedSessions, approvedStarts: work?.approvedStarts,
            delegationRequests: work?.delegationRequests, coordinatorWasRunning: work?.coordinatorWasRunning,
        )
        await Task.detached(priority: .utility) {
            try? store.writeStatus(status)
            // The next launch restores after an unplanned end only if this run was released.
            if status.state == .released {
                store.markLaunchReleased(launchedAt: launchedAt)
            }
        }.value
    }
}

/// A planned restart releases its own hold (ADR 0059): the previous run ended regularly while its hold
/// was released and left a mark, and this launch followed within the window. An unplanned end (crash,
/// kill) releases it too when that run was released and began at least ten minutes earlier (addendum
/// of 20.11.2026). Anything else (crash loop, an end under the hold, a late start) keeps the hold.
@MainActor
public enum CockpitPlannedRestart {
    /// Judges a launch once, before its first window: the start question must not appear after a
    /// planned restart, where a habitual "Sicher öffnen" would leave every session closed again. The
    /// mark is read here on the main actor for that reason (one small file, once per launch) and is
    /// spent whatever the verdict. The release is the gate's own "Alles fortsetzen", so the launch
    /// then runs like one without a hold, and the global stop, project stops, session locks and the
    /// reserve decide every effect as before.
    @discardableResult
    public static func releaseAtLaunch(gate: CockpitRecoveryDecisionGate) -> Bool {
        releaseAtLaunch(gate: gate, store: LaunchHoldInbox(inbox: .standard))
    }

    @discardableResult
    static func releaseAtLaunch(gate: CockpitRecoveryDecisionGate, store: LaunchHoldInbox) -> Bool {
        let end = store.takePlannedEnd()
        let previousLaunch = store.swapLaunchRecord(.init(launchedAt: gate.createdAt))
        let verdict: LaunchHoldPlannedRestart.Verdict = gate.requiresDecision
            ? LaunchHoldPlannedRestart.verdict(
                end, previousLaunchCrashed: gate.previousLaunchCrashed, launchedAt: gate.createdAt,
                previousLaunch: previousLaunch,
            )
            : .hold("decided")
        guard verdict == .restore, gate.chooseRestoreSessions() else {
            var reason = "decided"
            if case let .hold(named) = verdict {
                reason = named
            }
            CockpitOrchestrationLog.logger.notice("launch hold kept: \(reason, privacy: .public)")
            return false
        }
        store.markLaunchReleased(launchedAt: gate.createdAt)
        // A crash restores only the cohort that was running (`restoreRemembered`), like "Alles fortsetzen".
        if gate.previousLaunchCrashed, let previousLaunch {
            let seconds = Int(gate.createdAt.timeIntervalSince(previousLaunch.launchedAt))
            CockpitOrchestrationLog.logger.notice(
                "launch hold released: unplanned end, crashed run began \(seconds, privacy: .public) s before",
            )
        } else if let end {
            let seconds = Int(gate.createdAt.timeIntervalSince(end.endedAt))
            CockpitOrchestrationLog.logger.notice(
                "launch hold released: planned restart, ended \(seconds, privacy: .public) s before this launch",
            )
        }
        return true
    }

    /// Called by the app's regular termination after its whole preparation. Only a released run
    /// leaves the mark: ending under the hold writes nothing, so the next launch never gets more
    /// than was released.
    public static func recordEnd(gate: CockpitRecoveryDecisionGate) {
        recordEnd(gate: gate, store: LaunchHoldInbox(inbox: .standard))
    }

    static func recordEnd(gate: CockpitRecoveryDecisionGate, store: LaunchHoldInbox, now: Date = Date()) {
        guard !gate.holdsAutomaticWork else { return }
        do {
            try store.recordPlannedEnd(.init(endedAt: now))
        } catch {
            CockpitOrchestrationLog.logger.error("planned restart mark not written; the next launch holds")
        }
    }
}
