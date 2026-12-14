import Foundation

/// When a facts-driven upkeep slot of the question loop is due (plan F3, step 5): on its first call, after
/// the session facts changed (`CockpitSessionFactsStore.revision` or the facts key, which carries the
/// lifecycle state), while the slot is `active` (it reads sources that send no event, e.g. rollout files
/// of running sessions), or after its safety net. `inbox` is an optional second revision (`CockpitInboxSignal`). Pure
/// value logic; the loop supplies revision and key.
struct CockpitFactsSlotSchedule<Token: Equatable> {
    private struct Entry {
        var revision: Int
        var inbox: Int
        var token: Token
        var startedAt: Date
    }

    private var entries: [String: Entry] = [:]

    func isDue(
        _ name: String, revision: Int, inbox: Int = 0, token: Token, active: Bool, net: TimeInterval, now: Date,
    ) -> Bool {
        guard let entry = entries[name] else { return true }
        return active || entry.revision != revision || entry.inbox != inbox || entry.token != token
            || now.timeIntervalSince(entry.startedAt) >= net || now < entry.startedAt
    }

    /// Records an admitted run at the revision and key it will read.
    mutating func started(_ name: String, revision: Int, inbox: Int = 0, token: Token, now: Date) {
        entries[name] = Entry(revision: revision, inbox: inbox, token: token, startedAt: now)
    }
}

extension CockpitRootView {
    /// The loop's facts-driven slots share one schedule; the launch hold is checked by the slots' work as before.
    @MainActor
    enum FactsSlotState {
        static var schedule = CockpitFactsSlotSchedule<CockpitSessionFactsStore.Key>()
    }

    /// True when `name` should run now. `active`: keep the tick cadence (running sessions); `net`: the longest
    /// pause without a facts change. Call `markFactsSlot` once the run was admitted.
    func factsSlotDue(
        _ name: String, active: Bool, net: TimeInterval, watchesInbox: Bool = false, now: Date = Date(),
    ) -> Bool {
        FactsSlotState.schedule.isDue(
            name, revision: CockpitSessionFactsStore.shared.revision,
            inbox: watchesInbox ? CockpitInboxSignal.revision : 0, token: sessionFactsKey,
            active: active, net: net, now: now,
        )
    }

    func markFactsSlot(_ name: String, watchesInbox: Bool = false, now: Date = Date()) {
        FactsSlotState.schedule.started(
            name, revision: CockpitSessionFactsStore.shared.revision,
            inbox: watchesInbox ? CockpitInboxSignal.revision : 0, token: sessionFactsKey, now: now,
        )
    }

    /// A periodic slot that runs only when `factsSlotDue` says so; single-flight like `periodic`.
    func factsSlot(
        _ name: String, active: Bool = false, net: TimeInterval, watchesInbox: Bool = false,
        _ work: @escaping @MainActor () async -> Void,
    ) {
        guard factsSlotDue(name, active: active, net: net, watchesInbox: watchesInbox) else { return }
        if CockpitQuestionLoop.runDetached(name, defersToInteraction: true, work) {
            markFactsSlot(name, watchesInbox: watchesInbox)
        }
    }

    var anySessionRunning: Bool {
        workspaceSessions.contains { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
    }
}
