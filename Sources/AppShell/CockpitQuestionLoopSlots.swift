import CoreDomain
import Foundation

/// Leased upkeep slots and the slot contract of the question loop (TC#81, analysis §4.6).
extension CockpitQuestionLoop {
    /// A periodic upkeep slot that needs a reader: it keeps `cadence` while one of `demand`'s leases is held
    /// and otherwise runs on the safety net (`CockpitSlotPolicy`).
    struct LeasedSlot {
        let name: String
        let cadence: TimeInterval
        let demand: CockpitSlotPolicy.Demand
        let work: @MainActor () async -> Void

        init(
            _ name: String, every cadence: TimeInterval, while leases: Set<CockpitLoopLease>,
            wakesOnInbox: Bool = false, _ work: @escaping @MainActor () async -> Void,
        ) {
            self.name = name
            self.cadence = cadence
            demand = .init(leases: leases, wakesOnInbox: wakesOnInbox)
            self.work = work
        }
    }

    static var slotPolicy = CockpitSlotPolicy()

    /// Starts the due slots of one tick, the most expensive first; returns the names it started.
    @discardableResult
    static func runLeased(
        _ slots: [LeasedSlot], held: Set<CockpitLoopLease>, inbox: Int, now: Date = Date(),
    ) -> [String] {
        let byName = Dictionary(slots.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var started: [String] = []
        for name in slotPolicy.ordered(slots.map(\.name)) {
            guard let slot = byName[name],
                  slotPolicy.isDue(
                      name, cadence: slot.cadence, demand: slot.demand, held: held, inbox: inbox, now: now,
                  )
            else { continue }
            // The run's task starts only after this synchronous call, so `started` precedes `finished`.
            if runDetached(name, now: now, defersToInteraction: true, slot.work) {
                slotPolicy.started(name, inbox: inbox, now: now)
                started.append(name)
            }
        }
        return started
    }

    /// Called by `runDetached` when a run that still owns its slot returns: the duration feeds the adaptive
    /// pause, the order and the `perf-rates` line.
    static func slotFinished(_ name: String, duration: Duration, now: Date = Date()) {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        CockpitSlotTimings.record(name, milliseconds: Int((seconds * 1000).rounded()))
        slotPolicy.finished(name, duration: seconds, now: now)
    }

    /// The slot contract: `read` reads and computes off the main actor, `apply` hands only its result to
    /// the main actor. Single-flight, stall log and abandon like every slot. A cancelled run applies nothing.
    @discardableResult
    static func runDetached<Value: Sendable>(
        _ name: String, now: Date = Date(), defersToInteraction: Bool = false,
        read: @escaping @Sendable () async -> Value, apply: @escaping @MainActor (Value) -> Void,
    ) -> Bool {
        runDetached(name, now: now, defersToInteraction: defersToInteraction) {
            let value = await Task.detached(priority: .utility) { await read() }.value
            guard !Task.isCancelled else { return }
            apply(value)
        }
    }

    /// When the next heartbeat starts: one `interval` after the last one began, so its own work does not
    /// stretch the question cadence, and never sooner than `minimumGap` after an overrunning tick.
    static func nextTick(
        after start: ContinuousClock.Instant, now: ContinuousClock.Instant = .now,
    ) -> ContinuousClock.Instant {
        max(start + interval, now + minimumGap)
    }

    static let minimumGap: Duration = .seconds(1)
}

extension CockpitRootView {
    /// The per-tick question pass: Codex screens, then the question center with its Mac banners. Exempt from
    /// leases (TC#81): it runs every tick, also for a hidden tile while the window is minimized.
    func runQuestionPass() async {
        refreshCodexScreenActivity()
        await CockpitInteractionQuiet.quietTurn()
        retainQuestionSnoozes()
        refreshQuestionCenter()
    }

    /// The loop runs once the workspace stood: a session missing from it is gone, a closed tile without a
    /// process reads no question (#161).
    private func retainQuestionSnoozes() {
        guard !questionCenter.snoozeStore.ledger.entries.isEmpty else { return }
        let tiles = allWorkspaceSessions
        guard !tiles.isEmpty else { return }
        let stopped = workspaceTiles.closedSessions(in: tiles).map(\.id).filter {
            runtimeStore.runtime(for: $0)?.lifecycle.isRunning != true
        }
        questionCenter.snoozeStore.retain(tiles: Set(tiles.map(\.id)), endingDueOf: Set(stopped), now: Date())
    }
}

/// What Claude's pass changed for the question center: a new attention or permission prompt.
struct ClaudeQuestionSignal: Equatable {
    let attention: [SessionID: ClaudeAttention]
    let blocked: Set<SessionID>

    @MainActor
    static var current: Self {
        Self(attention: ClaudeActivityMonitor.shared.attention, blocked: ClaudeActivityMonitor.shared.blocked)
    }
}
