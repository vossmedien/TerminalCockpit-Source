import CoreDomain
import Foundation
import SessionFeature

/// One status for a session, shared by sidebar, canvas, tiles and orchestration. It looks at the
/// main agent, its subagents and its background work together: a session whose main agent idles
/// while subagents or background shells run is never "ready".
enum SessionStatus: Equatable, Hashable, Sendable {
    case working
    case subagents(Int)
    case background(Int)
    /// Background work not known yet: never "ready", but no work either, and no finish when it
    /// becomes known.
    case checking
    /// The CLI is running, but its original orchestration context has not been rebound.
    case unavailable
    case waiting
    /// Stopped at a usage or budget limit; it goes on when the limit resets, not by the user.
    case limited
    /// The native goal stalled on a prerequisite, without an actual question to the user.
    case blocked
    /// The provider refuses every turn for lack of credit (HTTP 402, insufficient balance or quota). Not a
    /// limit: nothing resets it, so it neither rests nor waits for a reset (TC#70, ADR 0055 point 21).
    case outOfCredit
    /// The native Goal is paused; a live process alone never makes it working or ready.
    case paused
    case ready
    case done
    case stopped
    case scopeStopped(CockpitStopOrigin?)
    case sleeping
    case resourceWaiting
    case resourceUnknown
    case failed

    /// What is known about a session right now.
    struct Signals: Equatable {
        var activity: SidebarSessionActivity
        var activeSubagents = 0
        var backgroundTasks = 0
        /// Linked Cockpit sessions with observed work, separate from native children and shells.
        var activeWorkers = 0
        /// The native or Claude goal says it is complete.
        var goalComplete = false
        var hasOpenQuestion = false
        var hasFailure = false
        /// A usage or budget limit holds the session.
        var isLimited = false
        /// The provider refused the last turn for lack of credit (`sessionCreditRefused`).
        var isOutOfCredit = false
        var isGoalPaused = false
        /// Explicit user stop, distinct from a main process that exited while children still work.
        var isScopeStopped = false
        var stopOrigin: CockpitStopOrigin?
        /// A saved or currently reattaching terminal has no confirmed foreground state yet.
        var isRestoring = false
        /// The session's background work is not known yet; it may not count as resting.
        var workUnknown = false
        var contextUnavailable = false
        /// This app run has not attached the tile, but the PTY host still runs its process (TC#66).
        var processDetached = false

        /// Only a read host inventory that lists the tile's process proves it; an unread host proves
        /// nothing. A terminal this run attached or saw end needs no inventory, which may lag behind it.
        static func processDetached(
            lifecycle: TerminalLifecycleState?, session: SessionID, hostKeys: Set<String>?,
        ) -> Bool {
            switch lifecycle {
            case .starting, .running, .stopping, .exited: return false
            case .idle, .failed, nil: break
            }
            guard let hostKeys else { return false }
            return WriterClaimRelease.hostServes(session, keys: hostKeys)
        }

        /// A problem counts only on an open tile: a closed tile whose worktree is gone needs nothing,
        /// and neither does an open one that is not running; it only waits to be closed.
        static func isFailure(
            restorationFailed: Bool, activityFailed: Bool, tileVisible: Bool, workingDirectoryRemoved: Bool = false,
        ) -> Bool {
            tileVisible && !workingDirectoryRemoved && (restorationFailed || activityFailed)
        }

        /// An open question always asks (a snooze only rests its card). A decision the coordinator
        /// judged comes before work behind an idle main agent, but is stale once that agent works.
        static func asks(question: Bool, decision: Bool, activity: SidebarSessionActivity) -> Bool {
            question || (decision && activity != .working)
        }

        /// A current catalog that lists only some children proves nothing about the omitted ones:
        /// an idle main agent with no visible running item may still own unfinished work.
        static func omitsWork(_ work: SessionBackgroundWork?, isCurrent: Bool) -> Bool {
            guard let work, isCurrent else { return false }
            return work.hasMore && work.running.isEmpty
        }
    }

    /// A resting session at a usage limit cannot proceed even with a question answered. The
    /// question stays in its card and status explanation; live work still outranks that limit.
    static func resolve(_ signals: Signals) -> Self {
        if signals.isScopeStopped {
            return .scopeStopped(signals.stopOrigin)
        }
        if let resource = signals.activity.resourceStatus {
            return resource
        }
        if signals.hasFailure {
            return .failed
        }
        if signals.isRestoring {
            return .checking
        }
        if let held = heldStatus(signals) {
            return held
        }
        if signals.hasOpenQuestion || signals.activity == .waiting {
            return .waiting
        }
        if signals.activity == .working {
            return .working
        }
        if signals.activeSubagents > 0 {
            return .subagents(signals.activeSubagents)
        }
        if signals.backgroundTasks > 0 || signals.activeWorkers > 0 || signals.activity == .background {
            return .background(max(signals.backgroundTasks + signals.activeWorkers, 1))
        }
        if signals.activity == .stopped {
            // Not attached after a restart is not stopped: the process may work on, so nothing that
            // rests on "stopped" (cancelled report, automatic close) may act on it.
            return signals.processDetached ? .unavailable : .stopped
        }
        return restingStatus(signals)
    }

    /// No credit, then a limit: both hold only a session with nothing running.
    private static func heldStatus(_ signals: Signals) -> Self? {
        guard !signals.activity.isBusy, signals.activeSubagents == 0, signals.backgroundTasks == 0,
              signals.activeWorkers == 0, signals.activity != .stopped else { return nil }
        if signals.isOutOfCredit {
            return .outOfCredit
        }
        return signals.isLimited ? .limited : nil
    }

    private static func restingStatus(_ signals: Signals) -> Self {
        if signals.isGoalPaused {
            return .paused
        }
        if signals.activity == .blocked {
            return .blocked
        }
        if signals.contextUnavailable {
            return .unavailable
        }
        if signals.workUnknown {
            return .checking
        }
        return signals.goalComplete ? .done : .ready
    }

    /// Something still runs for this session, in the foreground or behind it.
    var isBusy: Bool {
        switch self {
        case .working, .subagents, .background: true
        default: false
        }
    }

    /// Something runs, or may: closing the session could end work nobody has seen yet.
    var mayBeBusy: Bool {
        isBusy || self == .checking || self == .unavailable || self == .resourceUnknown || self == .resourceWaiting
    }

    /// The state a finish animation celebrates: work ended without a problem.
    static func finished(from previous: Self, to current: Self) -> Bool {
        previous.isBusy && (current == .done || current == .ready)
    }
}
