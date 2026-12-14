import Foundation

/// Revision of the delegation inbox folder (`DelegationInbox.standard.directory`), bumped by the existing
/// directory monitor in `CockpitLeadHandbackObservation`. Control slots read it so they scan their
/// receipts only after a change (plan F3, step 2). In memory only: a restart runs every slot once.
@MainActor
enum CockpitInboxSignal {
    private(set) static var revision = 0
    /// True while the monitor watches the folder. It is installed by the first worker-report pass outside
    /// the launch hold; until then no change is seen, so every control slot keeps its tick cadence.
    static var isLive = false

    static func bump() {
        revision &+= 1
    }
}

/// When an inbox-driven control slot is due: on its first call, after an inbox change, while its last
/// run saw an unfinished receipt of its kind (it must keep driving it), or after the safety net.
/// Never twice within `minimumInterval`: a slot's own receipt writes wake the monitor again.
struct CockpitControlSlotSchedule {
    static let safetyNet: TimeInterval = 60
    static let minimumInterval: TimeInterval = 1

    private struct Entry {
        var revision: Int
        var startedAt: Date
        var run: Int
        /// Set at start: until the run reports, its outcome is unknown and the slot stays due.
        var pending = true
    }

    private var entries: [String: Entry] = [:]
    private var runs = 0

    func isDue(_ name: String, revision: Int, live: Bool, now: Date) -> Bool {
        guard let entry = entries[name] else { return true }
        let elapsed = now.timeIntervalSince(entry.startedAt)
        guard elapsed >= Self.minimumInterval else { return false }
        return !live || entry.pending || revision != entry.revision || elapsed >= Self.safetyNet
    }

    /// A token for one run attempt; `started` records it only once the slot admitted the run.
    mutating func nextRun() -> Int {
        runs += 1
        return runs
    }

    /// Records an admitted run at the revision it will read.
    mutating func started(_ name: String, run: Int, revision: Int, now: Date) {
        entries[name] = Entry(revision: revision, startedAt: now, run: run)
    }

    /// An abandoned or superseded run does not overwrite the result of its successor.
    mutating func finished(_ name: String, run: Int, pending: Bool) {
        guard entries[name]?.run == run else { return }
        entries[name]?.pending = pending
    }
}

@MainActor
enum CockpitControlSlots {
    static var schedule = CockpitControlSlotSchedule()

    /// Runs `work` in its single-flight slot (`CockpitQuestionLoop.runDetached`) when the schedule says
    /// it is due. `work` returns whether unfinished work of its kind remains or could not be judged.
    static func run(
        _ name: String, defersToInteraction: Bool, now: Date = Date(),
        _ work: @escaping @MainActor () async -> Bool,
    ) {
        let revision = CockpitInboxSignal.revision
        guard schedule.isDue(name, revision: revision, live: CockpitInboxSignal.isLive, now: now) else { return }
        let token = schedule.nextRun()
        // The run's task starts only after this synchronous call, so `started` precedes its `finished`.
        let admitted = CockpitQuestionLoop.runDetached(name, now: now, defersToInteraction: defersToInteraction) {
            let pending = await work()
            schedule.finished(name, run: token, pending: pending)
        }
        if admitted {
            schedule.started(name, run: token, revision: revision, now: now)
        }
    }
}
