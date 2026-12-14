import AppKit
import Foundation

/// A demand for the question loop's periodic upkeep (TC#81, analysis §4.6): an area that needs a slot's
/// result holds a lease of its kind. A leased slot keeps its cadence only while one of its leases is held;
/// without one it runs on the safety net (`CockpitSlotPolicy.safetyNet`). Questions, approvals, delivery,
/// stop control and the launch hold take no lease: they run every tick.
enum CockpitLoopLease: String, CaseIterable, Sendable {
    /// A Cockpit window is on screen: not minimized, not hidden, not fully covered.
    case visible
    /// The Cockpit is the frontmost app.
    case focused
    /// A session runs a turn (Codex "esc to interrupt", Claude's working state). Held 45 s past the last
    /// working observation: the final answer, a turn limit and a limit switch are read after the turn ends.
    case workingSession
    /// A delegation is waiting, claimed or being planned, or the inbox monitor is not live: it is installed only
    /// outside the launch hold, so under it no inbox change wakes the cycle that serves a board "Starten" click.
    /// Held 45 s past the last one, so the worker's start (trust prompt, first brief) still finds the delegation
    /// cycle at its cadence.
    case openReceipt
}

/// The held leases with their expiry. An area renews its lease while it needs the work and returns it
/// when it no longer does; a lease nobody renews ends after `duration` (T3's 45 s), so a forgotten
/// grant cannot keep the upkeep at full cadence.
struct CockpitLoopLeases: Equatable {
    static let duration: TimeInterval = 45

    private var expiry: [CockpitLoopLease: Date] = [:]

    mutating func grant(_ lease: CockpitLoopLease, now: Date, for duration: TimeInterval = Self.duration) {
        expiry[lease] = now.addingTimeInterval(duration)
    }

    mutating func revoke(_ lease: CockpitLoopLease) {
        expiry[lease] = nil
    }

    /// Grants while `needed`, returns the lease at once when not: the observing area knows it ended.
    mutating func observe(_ lease: CockpitLoopLease, needed: Bool, now: Date) {
        if needed {
            grant(lease, now: now)
        } else {
            revoke(lease)
        }
    }

    func held(now: Date) -> Set<CockpitLoopLease> {
        Set(expiry.filter { now < $0.value }.keys)
    }
}

/// The process-wide lease table the question loop reads each tick.
@MainActor
enum CockpitLoopDemand {
    static var leases = CockpitLoopLeases()

    /// The window, session and delegation areas report their demand; one cheap pass over the app's windows and
    /// in-memory sets, no screen or file read.
    static func observe(now: Date = Date()) {
        let windows = NSApp?.windows ?? []
        leases.observe(.visible, needed: windows.contains(where: isOnScreen), now: now)
        leases.observe(.focused, needed: NSApp?.isActive == true, now: now)
        // A fresh subscription refusal (TC#165) owes its sender a switch and an answer within a minute.
        let refused = ClaudeActivityMonitor.shared.subscriptionRefusals.values.contains {
            ($0.at ?? .distantPast) > now.addingTimeInterval(-120)
        }
        let working = !CodexScreenActivity.shared.working.isEmpty || !ClaudeActivityMonitor.shared.working.isEmpty
            || refused
        // Granted, never returned early: the slots that read a turn's outcome have their work once it ends.
        if working {
            leases.grant(.workingSession, now: now)
        }
        if hasOpenDelegation {
            leases.grant(.openReceipt, now: now)
        }
    }

    private static var hasOpenDelegation: Bool {
        !CockpitDelegationDeferrals.waiting.isEmpty || !CockpitDelegationDeferrals.claimed.isEmpty
            || !CockpitDelegationDeferrals.inFlight.isEmpty
            || CockpitQuestionLoop.inFlight.contains { CockpitSlotTimings.family($0) == "delegation-*" }
            || !CockpitInboxSignal.isLive
    }

    static func held(now: Date = Date()) -> Set<CockpitLoopLease> {
        leases.held(now: now)
    }

    private static func isOnScreen(_ window: NSWindow) -> Bool {
        window.isVisible && !window.isMiniaturized && window.canBecomeMain
            && window.occlusionState.contains(.visible)
    }
}
