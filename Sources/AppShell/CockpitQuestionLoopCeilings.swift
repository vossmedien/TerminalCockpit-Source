import CoreDomain
import Foundation

/// Slots the watchdog must not abandon while they wait on a bounded piece of work (TC#164). Every slot is
/// abandoned `abandonAfter` after its start; a held slot only `abandonAfter` after its hold last applied,
/// so the work after the hold (a resumed goal) gets the usual ceiling of its own.
extension CockpitQuestionLoop {
    struct Hold {
        /// What the slot awaits, named in its stall log.
        let step: String
        /// The subjects that hold the slot now; empty when nothing does.
        let subjects: @MainActor () -> Set<SessionID>
    }

    struct HoldState: Equatable {
        var subjects: Set<SessionID>
        var since: Date
        var lastHeld: Date
    }

    /// A limit switch waits for its target up to `packageLimit`, then the acceptance window and the rollback.
    /// Only switches of sessions the limit switch handles hold it, never a manual switch elsewhere.
    static var holds: [String: Hold] = [
        "limit-switch": Hold(step: "a runtime switch awaiting its target") {
            CockpitRuntimeSwitchTransactions.live.intersection(CockpitLimitSwitch.handled.keys)
        },
    ]

    static var holdStates: [String: HoldState] = [:]

    /// Outer bound of one unchanged hold: the longest acceptance wait plus `abandonAfter` for start and
    /// rollback. A switch hung past it in an await without a deadline is abandoned like any slot,
    /// `abandonAfter` after the hold last applied (about `holdCeiling + abandonAfter` after it began).
    /// The hold is read only when a tick finds the slot busy, so each bound is met to within one tick.
    static var holdCeiling: TimeInterval {
        TimeInterval((CockpitRootView.packageLimit + CockpitRootView.acceptanceWindow).components.seconds)
            + abandonAfter
    }

    static func shouldAbandon(slot: String, startedAt: Date, now: Date) -> Bool {
        if holdApplies(slot: slot, startedAt: startedAt, now: now) {
            return false
        }
        let lastHeld = holdStates[slot].map { max($0.lastHeld, startedAt) } ?? startedAt
        return shouldAbandon(startedAt: lastHeld, now: now)
    }

    /// True while the slot's hold applies within `holdCeiling`; names the held step for the stall log and
    /// drops that name once the hold ends. A state from an earlier run of the slot starts over.
    private static func holdApplies(slot: String, startedAt: Date, now: Date) -> Bool {
        guard let hold = holds[slot] else { return false }
        if let state = holdStates[slot], state.lastHeld < startedAt {
            holdStates[slot] = nil
        }
        let subjects = hold.subjects()
        let named = CockpitLoopSlotWatchdog.steps[slot]
        guard !subjects.isEmpty else {
            if named?.label == hold.step {
                CockpitLoopSlotWatchdog.steps[slot] = nil
            }
            return false
        }
        var state = holdStates[slot] ?? HoldState(subjects: subjects, since: now, lastHeld: now)
        if state.subjects != subjects {
            state = HoldState(subjects: subjects, since: now, lastHeld: now)
        }
        guard now.timeIntervalSince(state.since) < holdCeiling else { return false }
        state.lastHeld = now
        holdStates[slot] = state
        if named == nil {
            CockpitLoopSlotWatchdog.steps[slot] = .init(label: hold.step, since: state.since)
        }
        return true
    }
}
