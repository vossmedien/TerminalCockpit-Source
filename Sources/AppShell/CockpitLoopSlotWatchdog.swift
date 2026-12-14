import Foundation

/// What a busy loop slot is doing, for its stall log. Build 1614 logged only "delegations busy for
/// 259s"; the cause (a Claude restart waiting minutes for its start inside the intake slot) and a
/// starved main thread looked the same. The log now names the slot's current step and how late the
/// main actor ran a hop recently: one slot late is a hung await, every slot late is starvation.
@MainActor
enum CockpitLoopSlotWatchdog {
    struct Step: Equatable {
        let label: String
        let since: Date
    }

    /// The slot a task runs in; nested slots and child tasks inherit or replace it.
    @TaskLocal nonisolated static var slot: String?
    static var steps: [String: Step] = [:]

    /// Names the await a slot is about to enter. Outside a slot it does nothing.
    static func step(_ label: String, now: Date = Date()) {
        guard let slot else { return }
        steps[slot] = Step(label: label, since: now)
    }

    static func finished(_ slot: String) {
        steps[slot] = nil
    }

    static func stallMessage(slot: String, startedAt: Date, now: Date, lag: MainActorLag.Reading) -> String {
        var message = "loop slot \(slot) busy for \(Int(now.timeIntervalSince(startedAt)))s"
        if let step = steps[slot] {
            message += ", awaiting \(step.label) for \(Int(now.timeIntervalSince(step.since)))s"
        } else {
            message += ", awaiting an unnamed step"
        }
        return message + "; main actor lag \(lag.latestMilliseconds) ms, worst \(lag.worstMilliseconds) ms in 60 s"
    }
}

/// How late a hop onto the main actor runs, sampled once a second off the main thread. The ceiling:
/// one empty main-actor job per second; it measures queueing, not which job blocks.
final class MainActorLag: @unchecked Sendable {
    struct Reading: Equatable {
        let latestMilliseconds: Int
        let worstMilliseconds: Int
    }

    static let shared = MainActorLag()
    static let window: TimeInterval = 60

    private let lock = NSLock()
    private var samples: [(at: Date, milliseconds: Int)] = []
    private var probe: Task<Void, Never>?

    func startIfNeeded() {
        lock.withLock {
            guard probe == nil else { return }
            probe = Task.detached(priority: .utility) { [weak self] in
                // Abfrageschleife: Messinstrument für Stall-Logs, 1 s Takt, ein Hauptthread-Sprung pro Sekunde; dient nur der Diagnose der Slots.
                while !Task.isCancelled {
                    let start = ContinuousClock.now
                    await MainActor.run {}
                    self?.record(Int(start.duration(to: .now) / .milliseconds(1)))
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    func record(_ milliseconds: Int, at now: Date = Date()) {
        lock.withLock {
            samples.append((now, milliseconds))
            samples.removeAll { now.timeIntervalSince($0.at) > Self.window }
        }
    }

    func reading(now: Date = Date()) -> Reading {
        lock.withLock {
            let recent = samples.filter { now.timeIntervalSince($0.at) <= Self.window }
            return Reading(
                latestMilliseconds: recent.last?.milliseconds ?? 0,
                worstMilliseconds: recent.map(\.milliseconds).max() ?? 0,
            )
        }
    }
}
