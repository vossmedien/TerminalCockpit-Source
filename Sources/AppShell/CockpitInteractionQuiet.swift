import AppKit
import Foundation

/// Interaction precedence for the 5-s loop work that still runs on the main actor: while the user
/// scrolls, drags or resizes, a loop slot or step waits for a short quiet period before it starts.
/// 1704 (Time Profiler, Sessions scroll): the loop steps held the main thread in runs of 60 ms to
/// 1.4 s between scroll frames (284 ms/s stall). The loops' work is unchanged, only deferred.
/// Ceiling: a slot waits at most `maximumDelay`, then runs even while the scroll continues; moving
/// the computations off the main actor (ADR 0046) removes that remaining overlap.
@MainActor
enum CockpitInteractionQuiet {
    static let quietPeriod: TimeInterval = 1
    static let maximumDelay: TimeInterval = 8
    private(set) static var lastInteraction = Date.distantPast
    private static var monitor: Any?
    private static var boundsObserver: NSObjectProtocol?

    static func installIfNeeded() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.scrollWheel, .leftMouseDragged, .rightMouseDragged, .magnify, .swipe]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            noteInteraction()
            return event
        }
        // Scrolling by the scroll bar, momentum or accessibility moves a clip view without a wheel event.
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: nil, queue: .main,
        ) { note in
            guard note.object is NSClipView else { return }
            MainActor.assumeIsolated { noteInteraction() }
        }
    }

    static func noteInteraction(at now: Date = Date()) {
        lastInteraction = now
    }

    static func isInteracting(now: Date = Date()) -> Bool {
        now.timeIntervalSince(lastInteraction) < quietPeriod
    }

    /// Returns once the user has paused for `quietPeriod`, or `maximumDelay` after `start`.
    /// `interacting`: the app's own state; tests pass theirs instead of touching the shared one.
    static func untilQuiet(
        since start: Date = Date(), interacting: @MainActor () -> Bool = { isInteracting() },
    ) async {
        while interacting(), Date().timeIntervalSince(start) < maximumDelay {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A quiet moment and a run-loop turn of its own (`CockpitLoopTurns`). An interaction that
    /// began while the slot waited for its turn sends it back to waiting (Codex review of
    /// 97fc6820: queued slots started during a new scroll); `maximumDelay` counts from the first
    /// wait, so the bound stays as before.
    static func quietTurn(interacting: @MainActor () -> Bool = { isInteracting() }) async {
        let start = Date()
        repeat {
            await untilQuiet(since: start, interacting: interacting)
            await CockpitLoopTurns.next()
        } while interacting() && Date().timeIntervalSince(start) < maximumDelay
    }
}

/// Spreads the main-actor loop work of one tick over separate run-loop turns. Every 5 s about 25
/// upkeep slots fell due together and ran back to back: one 0.5-s run (1709 Time Profiler) during
/// which neither input nor drawing was handled. Each caller now starts from its own timer, `gap`
/// after the previous start, so events are handled between them; the work itself is unchanged.
/// Ceiling: one slot's own synchronous part still runs in one piece.
@MainActor
enum CockpitLoopTurns {
    static let gap: Duration = .milliseconds(12)
    private static var nextStart = ContinuousClock.now
    private static var lastStart: ContinuousClock.Instant?

    static func next() async {
        let now = ContinuousClock.now
        let start = max(now + .milliseconds(1), nextStart)
        nextStart = start + gap
        try? await Task.sleep(until: start)
        // Timers that came due while a long slot held the main actor all fire together and would
        // resume back to back (Codex review of 97fc6820). The gap holds between actual starts.
        while let lastStart, ContinuousClock.now < lastStart + gap {
            try? await Task.sleep(until: lastStart + gap)
        }
        lastStart = .now
    }
}
