import AppKit
import Foundation

/// The Mac's sleep, so the stall sweep does not count it as standstill. A night with the lid closed made
/// every tile with an open goal look idle for eight hours at the first sweep after waking. The wall clock
/// runs on while the Mac sleeps, the uptime clock (`systemUptime`) stands still; their difference between
/// two samples is the time asleep. Samples come once a minute from the watchdog slot and right before
/// sleep and after waking (NSWorkspace), so a phase is known at the first pass after the wake.
@MainActor
enum CockpitWatchdogSleepClock {
    /// Sleep phases seen in this run, oldest first, kept for two days.
    private(set) static var phases: [DateInterval] = []
    private static var last: (wall: Date, uptime: TimeInterval)?
    private static var observers: [NSObjectProtocol] = []
    /// A gap below this is scheduling jitter, not sleep.
    static let minimumGap: TimeInterval = 30
    static let kept: TimeInterval = 2 * 24 * 60 * 60

    /// Compares both clocks with the previous sample and records the time the uptime clock missed.
    static func sample(wall: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        observeSleepAndWake()
        defer { last = (wall, uptime) }
        guard let last else { return }
        let slept = wall.timeIntervalSince(last.wall) - (uptime - last.uptime)
        guard slept >= minimumGap else { return }
        note(DateInterval(start: wall.addingTimeInterval(-slept), end: wall), now: wall)
    }

    /// Adds a phase, merging overlaps, and drops phases older than `kept`.
    static func note(_ phase: DateInterval, now: Date) {
        var merged = phases.filter { now.timeIntervalSince($0.end) < kept }
        if let previous = merged.last, previous.end >= phase.start {
            merged[merged.count - 1] = DateInterval(
                start: min(previous.start, phase.start), end: max(previous.end, phase.end),
            )
        } else {
            merged.append(phase)
        }
        phases = merged
    }

    static func reset() {
        phases = []
        last = nil
    }

    private static func observeSleepAndWake() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { sample() }
            }
        }
    }
}

extension CockpitStallGuard {
    /// The seconds of `from…to` the Mac was awake: the span less every sleep phase inside it.
    nonisolated static func awake(from start: Date, to end: Date, asleep: [DateInterval]) -> TimeInterval {
        let span = end.timeIntervalSince(start)
        guard span > 0 else { return span }
        let slept = asleep.reduce(0.0) { sum, phase in
            sum + max(0, min(phase.end, end).timeIntervalSince(max(phase.start, start)))
        }
        return span - slept
    }
}
