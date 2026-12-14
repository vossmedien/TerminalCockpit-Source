import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A goal end asked while the tile shows a choice or permission prompt (F7E52D67, build 1969): a Return
/// there answers it, and the wait for the input outlived the 300 s loop slot, whose cancel came back as
/// "Swift.CancellationError" (applied 0). The end now types nothing into the dialog: its receipt names
/// the held state at once, and `/goal clear` follows exactly once after the dialog closed.
@MainActor
enum CockpitDeferredGoalClears {
    typealias GoalRequest = CockpitInboxFeature.SessionGoalRequest

    struct Entry: Equatable {
        /// The conversation the end was asked for; a tile that switched conversations drops it.
        let conversation: String?
        let objective: String?
        let interruptsTurn: Bool
        var waitsForTurnEnd = false
        let since: Date
    }

    /// What became of a watched clear (`watch`).
    enum Outcome { case ended, dialog, failed(Error) }
    enum Decision: Equatable { case wait, drop, clear }

    /// One held end per tile; a later request replaces it. Kept while the tile is stopped: the sweep
    /// never starts a tile for it, it applies once the same conversation runs again.
    static var pending: [SessionID: Entry] = [:]
    /// Ends taken from `pending` and not finished: the sweep never starts a second one.
    static var running = Set<SessionID>()
    /// Tiles any Claude goal end runs for; a second end or a goal set for the tile waits (no double Escape,
    /// no clear typed after a newer goal).
    static var ending = Set<SessionID>()
    /// Tiles whose requested end is accepted and its task not yet finished, counted per request.
    static var queued: [SessionID: Int] = [:]
    /// Tiles a goal set runs for in its own task; a later goal request for the tile waits for it.
    static var setting = Set<SessionID>()
    static let watchInterval: Duration = .seconds(2)
    static let lifetime: TimeInterval = 24 * 3600
    /// A claimed clear's wait for a running end of its tile: own-end grace, input deadline and confirmation.
    static let busyWaitLimit: Duration = .seconds(
        CockpitSessionGoalEnd.ownEndGrace + CockpitSessionInputs.goalDeadline + CockpitSessionInputs.confirmation + 30,
    )
    static let busyPollInterval: Duration = .seconds(1)

    static func tileBusy(_ sessionID: SessionID) -> Bool {
        ending.contains(sessionID) || queued[sessionID] != nil || setting.contains(sessionID)
    }

    static func enqueue(_ sessionID: SessionID) {
        queued[sessionID, default: 0] += 1
    }

    static func dequeue(_ sessionID: SessionID) {
        let left = (queued[sessionID] ?? 1) - 1
        queued[sessionID] = left > 0 ? left : nil
    }

    /// A set stays unclaimed while its tile is busy; a clear is claimed at once and waits in its own task, so
    /// it reads `running`, not `queued` (TC#197: clear 7d3e9a12 waited unclaimed behind an own end, 3.12.).
    static func waitsUnclaimed(clear: Bool, tileBusy: Bool) -> Bool {
        !clear && tileBusy
    }

    /// Clears are claimed before sets, each kind in its order. A set no older than a clear of its tile that
    /// `ends` it (admitted and permitted) is overtaken: never typed after that end, it gets its own receipt.
    static func claimPlan(_ requests: [GoalRequest], tile: (String) -> SessionID?, ends: (GoalRequest) -> Bool)
        -> (claim: [GoalRequest], overtaken: [GoalRequest]) {
        let clears = requests.filter { $0.clear == true }, ending = clears.filter(ends)
        let overtaken = requests.filter { set in
            set.clear != true && tile(set.session).map { id in
                ending.contains { $0.createdAt >= set.createdAt && tile($0.session) == id }
            } == true
        }
        return (clears + requests.filter { $0.clear != true && !overtaken.contains($0) }, overtaken)
    }

    static let overtakenLine = "Ziel nicht gesetzt: Ein neueres Zielende derselben Kachel hat diesen Auftrag überholt."
    static let busyLine = "Zielende nicht ausgeführt: Für die Kachel läuft noch ein Zielende oder Ziel. "
        + "Erst den Zielstand prüfen, dann erneut anfordern."

    /// A running end or set of the tile goes first, at most `busyWaitLimit`; false when it still runs.
    static func waitForRunningWork(on tile: SessionID?) async -> Bool {
        guard let tile else { return true }
        return await waitWhileBusy { ending.contains(tile) || setting.contains(tile) }
    }

    /// Waits while `busy` holds, at most `limit`; true once it no longer holds.
    static func waitWhileBusy(
        limit: Duration = busyWaitLimit, interval: Duration = busyPollInterval,
        clock: ContinuousClock = .init(), busy: @MainActor () -> Bool,
    ) async -> Bool {
        let deadline = clock.now.advanced(by: limit)
        while busy() {
            guard clock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: interval)
        }
        return true
    }

    static func hold(
        _ session: WorkspaceSession, objective: String?, interruptsTurn: Bool, waitsForTurnEnd: Bool = false,
        now: Date = Date(),
    ) -> ClaudeGoalClearHeldByDialog {
        pending[session.id] = .init(
            conversation: session.threadID?.lowercased(), objective: objective, interruptsTurn: interruptsTurn,
            waitsForTurnEnd: waitsForTurnEnd, since: now,
        )
        return ClaudeGoalClearHeldByDialog()
    }

    /// Waits for `typing` while `check` reads the tile every `watchInterval`: a goal read ended or a dialog
    /// stops the typing at once (it sends no Return into a dialog; a cancel lands in its next wait).
    static func watch(
        _ typing: Task<Void, Error>, interval: Duration = watchInterval,
        check: @escaping @MainActor () async -> Outcome?,
    ) async -> Outcome {
        final class Box { var outcome: Outcome? }
        let box = Box()
        let done = Task { @MainActor in
            do { try await typing.value; box.outcome = box.outcome ?? .ended } catch {
                box.outcome = box.outcome ?? .failed(error)
            }
        }
        while box.outcome == nil {
            try? await Task.sleep(for: interval)
            guard box.outcome == nil, let seen = await check() else { continue }
            box.outcome = seen
            typing.cancel()
        }
        await done.value
        return box.outcome ?? .ended
    }

    /// Nothing while a dialog is open, the tile does not run or an end is in flight; dropped once the
    /// conversation changed, a goal was set after the hold (a newer decision), the goal is gone or a day passed.
    static func decide(
        _ entry: Entry, conversation: String?, running: Bool, dialogOpen: Bool, goalPresent: Bool,
        inFlight: Bool, goalSetAt: Date? = nil, now: Date = Date(),
    ) -> Decision {
        if entry.conversation != conversation?.lowercased() || now.timeIntervalSince(entry.since) > lifetime
            || goalSetAt.map({ $0 > entry.since }) == true {
            return .drop
        }
        guard running, !dialogOpen, !inFlight else { return .wait }
        return goalPresent ? .clear : .drop
    }

    /// The entry for its one run, or nil while another runs or none is held.
    static func take(_ sessionID: SessionID) -> Entry? {
        guard !running.contains(sessionID), let entry = pending.removeValue(forKey: sessionID) else { return nil }
        running.insert(sessionID)
        return entry
    }

    static func finish(_ sessionID: SessionID) {
        running.remove(sessionID)
    }

    /// A cancelled wait is no reason a caller can act on; it is named instead of "CancellationError".
    nonisolated static func named(_ error: Error) -> Error {
        guard error is CancellationError else { return error }
        return NativeControlError(String(
            localized: "Zielende abgebrochen, bevor die Kachel es bestätigt hat; bitte erneut anfordern.",
            bundle: .main,
        ))
    }
}

extension CockpitRootView {
    /// A goal end or set of the tile a goal request names still runs in its own task: a set waits for it.
    func goalEndRuns(_ reference: String) -> Bool {
        runningGoalTile(reference).session.map { CockpitDeferredGoalClears.tileBusy($0.id) } == true
    }

    /// Whether the goal loop leaves this request unclaimed for now (`waitsUnclaimed`).
    func goalRequestWaits(_ request: CockpitInboxFeature.SessionGoalRequest) -> Bool {
        CockpitDeferredGoalClears.waitsUnclaimed(clear: request.clear == true, tileBusy: goalEndRuns(request.session))
    }

    /// The end a dialog held back (`CockpitDeferredGoalClears`), once that dialog closed; true when it acted.
    func endHeldGoalClear(_ session: WorkspaceSession, transcript: ClaudeTranscript) -> Bool {
        guard let entry = CockpitDeferredGoalClears.pending[session.id] else { return false }
        let decision = CockpitDeferredGoalClears.decide(
            entry, conversation: session.threadID,
            running: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
            dialogOpen: claudeDialogIsOpen(session.id),
            goalPresent: transcript.hasActiveGoal || transcript.isGoalPaused,
            inFlight: CockpitDeferredGoalClears.running.contains(session.id)
                || CockpitDeferredGoalClears.ending.contains(session.id),
            goalSetAt: transcript.goalSetAt,
        )
        if decision == .drop {
            CockpitDeferredGoalClears.pending[session.id] = nil
        }
        guard decision == .clear, let held = CockpitDeferredGoalClears.take(session.id) else { return false }
        Task {
            defer { CockpitDeferredGoalClears.finish(session.id) }
            do {
                _ = try await endSessionGoal(
                    session, reason: String(localized: "nachgeholt nach Dialogende", bundle: .main),
                    expectedObjective: held.objective, interruptsTurn: held.interruptsTurn,
                    waitsForTurnEnd: held.waitsForTurnEnd,
                )
            } catch {
                // A dialog open again holds it anew (`hold`); any other failure ends this one run.
                CockpitOrchestrationLog.logger.error("held goal end failed: \(error, privacy: .public)")
            }
        }
        return true
    }
}

/// A goal the Cockpit paused (`pauseLoopingClaudeGoals`) whose `/goal clear` never took: the pause is recorded,
/// yet the same goal runs on and its Stop hook keeps starting rounds. The reported adpilot worker 34530F7E
/// ran 63 rounds that way, each new pause asked its lead again (TC#190, 01.12.2026). The clear is typed again
/// instead, at most every `retryInterval` and `maxRetries` times, and no second question goes out.
@MainActor
enum CockpitPausedGoalClears {
    static let retryInterval: TimeInterval = 120
    static let maxRetries = 5
    static var retried: [SessionID: (at: Date, count: Int)] = [:]

    enum Check: Equatable {
        /// The pause took, or someone else decided since: the stored wait settles as before.
        case settle
        /// The goal still runs but has not shown it yet: nothing, so a note that came in does not end the pause.
        case wait
        /// The same goal runs rounds after the settled pause: clear it again.
        case clearAgain
    }

    /// The Cockpit's own pause (not the user's), the same goal still active and set before the pause: its clear
    /// did not take once a goal round started after the pause and the pause had time to settle. A note after the
    /// pause does not end it, after the Escape only a message lets the Stop hook run again, such as the lead
    /// note that held the typing slot. The user's own typing since (`userTypedAt`) and a goal set anew do.
    static func check(
        _ transcript: ClaudeTranscript, wait: ClaudeGoalWait, userTypedAt: Date? = nil, now: Date = Date(),
    ) -> Check {
        guard !wait.isManual, transcript.hasActiveGoal,
              let goal = transcript.goalCondition, CockpitSessionInputs.exactGoal(goal, wait.goal),
              (transcript.goalSetAt ?? .distantPast) <= wait.since,
              (userTypedAt ?? .distantPast) <= wait.since
        else { return .settle }
        guard now.timeIntervalSince(wait.since) > CockpitClaudeGoalLoops.pauseSettle,
              transcript.goalRounds.contains(where: { $0.start > wait.since })
        else { return .wait }
        return .clearAgain
    }

    /// True at most once per `retryInterval` and `maxRetries` times per tile; after that the watchdog names the
    /// goal that still runs (`exhausted`, `stallGuardPausedByCockpit`).
    static func mayRetry(_ sessionID: SessionID, now: Date = Date()) -> Bool {
        let last = retried[sessionID]
        guard now.timeIntervalSince(last?.at ?? .distantPast) >= retryInterval, (last?.count ?? 0) < maxRetries
        else { return false }
        retried[sessionID] = (now, (last?.count ?? 0) + 1)
        return true
    }

    static func exhausted(_ sessionID: SessionID) -> Bool {
        (retried[sessionID]?.count ?? 0) >= maxRetries
    }
}

extension CockpitRootView {
    /// A stored wait: its pause's clear is typed again while the goal runs on (`CockpitPausedGoalClears`); a
    /// restart still resumes it once. A wait the pause settled or someone else ended settles as before.
    func settleOrClearPausedGoal(
        _ wait: ClaudeGoalWait, session: WorkspaceSession, transcript: ClaudeTranscript,
    ) async {
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        let check = CockpitPausedGoalClears.check(transcript, wait: wait, userTypedAt: lifecycle?.lastUserKeystroke)
        guard check != .settle else {
            CockpitPausedGoalClears.retried[session.id] = nil
            return await settleStoredGoalWait(wait, session: session, transcript: transcript)
        }
        guard await !resumeGoalWaitAfterRestart(wait, session: session), check == .clearAgain,
              let lifecycle, !claudeDialogIsOpen(session.id), CockpitPausedGoalClears.mayRetry(session.id)
        else { return }
        CockpitOrchestrationLog.logger.notice("paused goal still runs in \(session.project, privacy: .public)")
        switch await relaunchClaudeWithGoalCommand(
            "/goal clear", in: session, allowsInterrupt: !transcript.isGoalCheckCapped, transcript: transcript,
        ) {
        case .relaunched:
            refreshGoalWaitAfterClearRelaunch(wait, session: session)
            return
        case .blocked: return
        case let .fallback(reason):
            ClaudeGoalChannel.logFallback(action: "paused_goal_clear_retry", session: session, reason: reason)
        }
        if !transcript.isGoalCheckCapped, !ClaudeDialogGuard.isOpen(session.id, screen: lifecycle.liveScreenText) {
            // Marked Escape fallback (SIGINT exits Claude 2.1.337); a single Escape opens no menu.
            try? lifecycle.send(Data("\u{1b}".utf8))
            try? await Task.sleep(for: .milliseconds(1500))
        }
        await typeGoalClearWhenSlotFree(session.id, tryRelaunch: false)
    }
}
